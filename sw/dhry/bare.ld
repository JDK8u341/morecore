OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS {
  . = 0x80000000;
  .text : { KEEP(*(.text.boot)) *(.text*) }
  . = ALIGN(4096) + 0x100;
  .rodata : { *(.srodata*) *(.rodata*) }
  .data : { *(.data*) *(.sdata*) }
  . = ALIGN(4);
  _copy_end = .;
  . = ALIGN(4096) + 0x400;
  _bss_start = .;
  .bss : { *(.bss*) *(.sbss*) *(COMMON) }
  . = ALIGN(4);
  _bss_end = .;
  ASSERT(_bss_end < 0x8000e000, "image overlaps worker stack")
  _stack = 0x80010000;
  /DISCARD/ : { *(.eh_frame*) *(.comment) }
}
