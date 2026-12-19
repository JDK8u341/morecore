// SPDX-License-Identifier: Apache-2.0
// AC880-CB C307 on Windows. Serve one local XVC link through the
// installed D2XX driver. No EEPROM, firmware update or GPIO resets.
using System;
using System.Net;
using System.Net.Sockets;
using System.IO;
using System.Text;
using System.Runtime.InteropServices;
using System.Threading;
using System.Diagnostics;

[assembly:DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
public sealed class McCable : IDisposable
{
    const string D = "ftd2xx.dll";
    [DllImport(D, CharSet = CharSet.Ansi)]
    static extern uint FT_OpenEx(string serial, uint mode, out IntPtr h);
    [DllImport(D)]
    static extern uint FT_Close(IntPtr h);
    [DllImport(D)]
    static extern uint FT_GetDeviceInfo(IntPtr h, out uint type, out uint id, [Out] byte[] serial, [Out] byte[] desc,
                                        IntPtr arg);
    [DllImport(D)]
    static extern uint FT_Purge(IntPtr h, uint mask);
    [DllImport(D)]
    static extern uint FT_SetUSBParameters(IntPtr h, uint input, uint output);
    [DllImport(D)]
    static extern uint FT_SetTimeouts(IntPtr h, uint rx, uint tx);
    [DllImport(D)]
    static extern uint FT_SetLatencyTimer(IntPtr h, byte delay);
    [DllImport(D)]
    static extern uint FT_SetBitMode(IntPtr h, byte mask, byte mode);
    [DllImport(D)]
    static extern uint FT_GetQueueStatus(IntPtr h, out uint avail);
    [DllImport(D)]
    static extern uint FT_Write(IntPtr h, byte[] data, uint size, out uint n);
    [DllImport(D)]
    static extern uint FT_Read(IntPtr h, [Out] byte[] data, uint size, out uint n);
    IntPtr h;
    static void Check(uint err, string op)
    {
        if (err != 0)
            throw new IOException(op + " returned " + err);
    }
    public void Dispose()
    {
        if (h != IntPtr.Zero)
        {
            FT_Close(h);
            h = IntPtr.Zero;
        }
    }
    void Send(byte[] d, int size = -1)
    {
        if (size == -1)
            size = d.Length;
        uint n;
        Check(FT_Write(h, d, (uint)size, out n), "send");
        if (n != size)
            throw new IOException("short write " + n);
    }
    int Recv(byte[] d, int size)
    {
        uint n;
        Check(FT_Read(h, d, (uint)size, out n), "recv");
        return (int)n;
    }
    uint Pending()
    {
        uint n;
        Check(FT_GetQueueStatus(h, out n), "pending");
        return n;
    }
    byte[] Any()
    {
        Thread.Sleep(15);
        var a = new byte[Pending()];
        if (a.Length != 0)
            Recv(a, a.Length);
        return a;
    }
    private McCable(string serial, int divisor)
    {
        if (!OperatingSystem.IsWindows() || !Environment.Is64BitProcess)
            throw new Exception("64-bit Windows required");
        if (!System.Text.RegularExpressions.Regex.IsMatch(serial, @"^C307[A-Z0-9]{8}$"))
            throw new ArgumentException("expected the C307 cable serial");
        Check(FT_OpenEx(serial, 1, out h), "open selected cable");
        try
        {
            uint type, id;
            byte[] sn = new byte[32], desc = new byte[128];
            Check(FT_GetDeviceInfo(h, out type, out id, sn, desc, IntPtr.Zero), "info");
            string name = Encoding.ASCII.GetString(desc).TrimEnd('\0');
            if (id != 0x04036014 || Encoding.ASCII.GetString(sn).TrimEnd('\0') != serial ||
                name != "Digilent USB Device" && !name.Contains("JTAG-SMT2"))
                throw new Exception("Unexpected device " + name + " " + id.ToString("x"));
            Console.WriteLine("Device " + name + " ID " + id.ToString("x"));
            Check(FT_SetUSBParameters(h, 65536, 65536), "buffer");
            Check(FT_SetTimeouts(h, 700, 1000), "timeout");
            Check(FT_SetLatencyTimer(h, 1), "latency");
            Check(FT_SetBitMode(h, 0, 0), "reset mode");
            Thread.Sleep(30);
            Check(FT_SetBitMode(h, 0, 2), "MPSSE");
            Thread.Sleep(30);
            Check(FT_Purge(h, 3), "clear");
            Send(new byte[] { 0x8a, 0x97, 0x8d, 0x85, 0x80, 0xe8, 0xeb, 0x86, (byte)divisor, (byte)(divisor >> 8),
                              0x87 });
            var r = Any();
            if (r.Length != 0)
                throw new IOException("Unexpected C307 setup response");
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    // XVC TDI/TDO vectors are LSB-first. The C307 accepts MPSSE
    // 3D/3F/6F, returning short captures aligned at the high bit.
    const int MaxBits = 8192;
    byte[] tx = new byte[MaxBits * 3 + 8], rx = new byte[MaxBits], width = new byte[MaxBits];
    bool low;
    static int Bit(byte[] b, int i) => (b[i >> 3] >> (i & 7)) & 1;
    byte[] Shift(int n, byte[] tms, byte[] tdi)
    {
        if (n < 1 || n > MaxBits)
            throw new ArgumentException("bits");
        int p = 0, x = 0, y = 0;
        var tdo = new byte[(n + 7) >> 3];
        while (p < n)
        {
            if (!low || Bit(tms, p) != 0)
            {
                int v = Bit(tdi, p), w = 1, m = Bit(tms, p);
                while (w < 6 && p + w < n && Bit(tdi, p + w) == v)
                {
                    m |= Bit(tms, p + w) << w;
                    w++;
                }
                low = ((m >> (w - 1)) & 1) == 0;
                if (!low)
                    m |= 1 << w;
                tx[x++] = 0x6f;
                tx[x++] = (byte)(w - 1);
                tx[x++] = (byte)(m | (v << 7));
                width[y++] = (byte)w;
                p += w;
            }
            else
            {
                int end = p + 1;
                while (end < n && Bit(tms, end) == 0)
                    end++;
                int size = (end - p) >> 3;
                if (size > 0)
                {
                    tx[x++] = 0x3d;
                    tx[x++] = (byte)(size - 1);
                    tx[x++] = (byte)((size - 1) >> 8);
                    for (int i = 0; i < size; i++)
                    {
                        int k = p >> 3, sh = p & 7;
                        tx[x++] = (byte)((tdi[k] >> sh) | (sh != 0 ? tdi[k + 1] << (8 - sh) : 0));
                        width[y++] = 8;
                        p += 8;
                    }
                }
                if (p < end)
                {
                    int r = end - p, value = 0;
                    for (int i = 0; i < r; i++)
                        value |= Bit(tdi, p + i) << i;
                    tx[x++] = 0x3f;
                    tx[x++] = (byte)(r - 1);
                    tx[x++] = (byte)value;
                    width[y++] = (byte)r;
                    p = end;
                }
            }
        }
        tx[x++] = 0x87;
        Send(tx, x);
        int got = Recv(rx, y);
        if (got != y)
            throw new IOException("Expected " + y + " bytes, got " + got + " on " + n + " bits");
        p = 0;
        for (int i = 0; i < y; i++)
        {
            int w = width[i], a = rx[i] >> (8 - w), sh = p & 7;
            tdo[p >> 3] |= (byte)(a << sh);
            if (sh + w > 8)
                tdo[(p >> 3) + 1] |= (byte)(a >> (8 - sh));
            p += w;
        }
        return tdo;
    }
    void VerifyId()
    {
        for (int k = 0; k <= 7; k++)
        {
            // 7+k high clocks to reset the TAP, low, high, low, low to Shift-DR.
            int lead = 11 + k, n = lead + 64 + 6;
            var tms = new byte[(n + 7) >> 3];
            var tdi = new byte[tms.Length];
            for (int i = 0; i < n; i++)
            {
                if (i < 7 + k || i == 8 + k || i >= lead + 64)
                    tms[i >> 3] |= (byte)(1 << (i & 7));
                if ((i % 7) == k % 7)
                    tdi[i >> 3] |= (byte)(1 << (i & 7));
            }
            var r = Shift(n, tms, tdi);
            ulong code = 0;
            for (int i = 0; i < 64; i++)
                code |= (ulong)Bit(r, i + lead) << i;
            Console.WriteLine("offset " + (lead % 8) + ": " + code.ToString("X16"));
            if ((code & 0xffffffff0fffffffUL) != 0x4ba0047703727093UL)
                throw new IOException("Expected XC7Z020 and ARM DAP");
        }
        if (Pending() != 0)
            throw new IOException("Unexpected extra response");
    }
    public static void CheckId(string serial, int div)
    {
        using (var c = new McCable(serial, div))
        {
            c.VerifyId();
        }
    }
    static byte[] ReadN(Stream st, int size)
    {
        byte[] b = new byte[size];
        int j = 0;
        while (j < size)
        {
            int m = st.Read(b, j, size - j);
            if (m == 0)
                throw new EndOfStreamException();
            j += m;
        }
        return b;
    }
    public static void Run(string serial, int divisor, int seconds)
    {
        const int port = 10201;
        if (divisor < 2 || divisor > 239 || seconds < 10 || seconds > 900)
            throw new ArgumentOutOfRangeException();
        using (var c = new McCable(serial, divisor))
        {
            c.VerifyId();
            TcpListener listener = new TcpListener(IPAddress.Loopback, port);
            listener.ExclusiveAddressUse = true;
            listener.Start(1);
            long total = 0;
            int count = 0;
            Console.WriteLine("Ready at 127.0.0.1:" + port);
            Console.Out.Flush();
            try
            {
                var timer = Stopwatch.StartNew();
                while (timer.Elapsed.TotalSeconds < seconds)
                {
                    if (!listener.Pending())
                    {
                        Thread.Sleep(80);
                        continue;
                    }
                    using (var conn = listener.AcceptTcpClient())
                    {
                        conn.NoDelay = true;
                        conn.ReceiveTimeout = 20000;
                        conn.SendTimeout = 10000;
                        var st = conn.GetStream();
                        Console.WriteLine("connected");
                        try
                        {
                            while (timer.Elapsed.TotalSeconds < seconds)
                            {
                                string cmd = "";
                                do
                                {
                                    int k = st.ReadByte();
                                    if (k < 0)
                                        throw new EndOfStreamException();
                                    if (k == 58)
                                        break;
                                    if (cmd.Length >= 10)
                                        throw new IOException("invalid request");
                                    cmd += (char)k;
                                } while (true);
                                byte[] resp;
                                if (cmd == "getinfo")
                                    resp = Encoding.ASCII.GetBytes("xvcServer_v1.0:" + MaxBits + "\n");
                                else if (cmd == "settck")
                                {
                                    int ns = BitConverter.ToInt32(ReadN(st, 4), 0);
                                    int d = (int)Math.Clamp(((long)ns * 30 + 999) / 1000 - 1, divisor, 65535);
                                    c.Send(new byte[] { 0x86, (byte)d, (byte)(d >> 8), 0x87 });
                                    resp = BitConverter.GetBytes(((d + 1) * 1000 + 29) / 30);
                                }
                                else if (cmd == "shift")
                                {
                                    int bits = BitConverter.ToInt32(ReadN(st, 4), 0);
                                    if (bits <= 0 || bits > MaxBits * 8)
                                        throw new IOException("unexpected XVC vector " + bits);
                                    int size = (bits + 7) >> 3;
                                    var tm = ReadN(st, size);
                                    var td = ReadN(st, size);
                                    // The AMD client can count the declared vector length in bytes.
                                    // Split long shifts at byte boundaries without changing TAP state.
                                    if (bits <= MaxBits)
                                        resp = c.Shift(bits, tm, td);
                                    else
                                    {
                                        resp = new byte[size];
                                        for (int j = 0; j < bits; j += MaxBits)
                                        {
                                            int span = Math.Min(MaxBits, bits - j), start = j >> 3,
                                                end = start + ((span + 7) >> 3);
                                            c.Shift(span, tm[start..end], td[start..end]).CopyTo(resp, start);
                                        }
                                    }
                                    total += bits;
                                    count++;
                                    if (count % 20000 == 0)
                                        Console.WriteLine(count + " shifts " + total + " clocks");
                                }
                                else
                                    throw new IOException("unknown XVC operation");
                                st.Write(resp, 0, resp.Length);
                            }
                        }
                        catch (EndOfStreamException)
                        {
                            Console.WriteLine("disconnected");
                        }
                        catch (IOException err) when (err.InnerException is SocketException)
                        {
                            Console.WriteLine("client disconnected");
                        }
                        if (count > 0)
                            break;
                    }
                }
            }
            finally
            {
                listener.Stop();
                Console.WriteLine(count + " shifts " + total + " clocks");
            }
        }
    }
}
