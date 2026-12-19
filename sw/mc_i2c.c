// SPDX-License-Identifier: GPL-2.0
// Carrier I2C bus on the PL. No HP0 mapping or PS service is required.
#include <linux/delay.h>
#include <linux/i2c-algo-bit.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <asm/sbi.h>
#include "mc_platform.h"

#define MC_SDA BIT(0)
#define MC_SCL BIT(1)
#define MC_RELEASE (MC_SDA | MC_SCL)
#define MC_DRIVE BIT(2)

struct mc_bus {
    struct i2c_adapter adapter;
    struct i2c_algo_bit_data bit;
    unsigned int lines;
};

static int mc_lines(unsigned int command)
{
    struct sbiret rc = sbi_ecall(MC_SBI_SYNC, 5, command, 0, 0, 0, 0, 0);

    return rc.error ? -ENODEV : (int)rc.value;
}

/* The I2C core holds the bus lock for an entire combined transfer.
 * The shadow stores what we release, independently of slave ACK/hold. */
static void mc_drive(struct mc_bus *bus, int line, int release)
{
    bus->lines = release ? bus->lines | line : bus->lines & ~line;
    mc_lines(MC_DRIVE | bus->lines);
}

static void mc_setsda(void *p, int value) { mc_drive(p, MC_SDA, value); }
static void mc_setscl(void *p, int value) { mc_drive(p, MC_SCL, value); }
static int mc_getsda(void *p) { return !!(mc_lines(0) & MC_SDA); }
static int mc_getscl(void *p) { return !!(mc_lines(0) & MC_SCL); }

static int mc_bus_idle(struct i2c_adapter *adap)
{
    /* A stuck line cannot be a legitimate ACK. Leave the bus alone. */
    return mc_lines(0) == MC_RELEASE ? 0 : -EBUSY;
}

static int mc_i2c_probe(struct platform_device *pdev)
{
    struct mc_bus *bus;
    struct i2c_adapter *adap;

    if (mc_lines(0) < 0) {
        dev_info(&pdev->dev, "PL I2C unavailable on this bitstream\n");
        return -ENODEV;
    }
    bus = devm_kzalloc(&pdev->dev, sizeof(*bus), GFP_KERNEL);
    if (!bus)
        return -ENOMEM;
    bus->lines = MC_RELEASE;
    mc_lines(MC_DRIVE | MC_RELEASE);
    udelay(10);
    if (mc_lines(0) != MC_RELEASE)
        return dev_err_probe(&pdev->dev, -EBUSY, "SDA or SCL held low\n");
    bus->bit = (struct i2c_algo_bit_data) {
        .data = bus,
        .setsda = mc_setsda, .setscl = mc_setscl,
        .getsda = mc_getsda, .getscl = mc_getscl,
        .pre_xfer = mc_bus_idle, .can_do_atomic = true,
        .udelay = 5, .timeout = msecs_to_jiffies(25),
    };
    adap = &bus->adapter;
    adap->owner = THIS_MODULE;
    adap->dev.parent = &pdev->dev;
    adap->dev.of_node = pdev->dev.of_node;
    adap->algo_data = &bus->bit;
    strscpy(adap->name, "MoreCore PL I2C", sizeof(adap->name));
    platform_set_drvdata(pdev, bus);
    return i2c_bit_add_bus(adap);
}

static void mc_i2c_remove(struct platform_device *pdev)
{
    struct mc_bus *bus = platform_get_drvdata(pdev);

    i2c_del_adapter(&bus->adapter);
    mc_lines(MC_DRIVE | MC_RELEASE);
}

static const struct of_device_id mc_i2c_match[] = {
    { .compatible = "morecore,sbi-i2c" }, { }
};
MODULE_DEVICE_TABLE(of, mc_i2c_match);

static struct platform_driver mc_i2c_driver = {
    .probe = mc_i2c_probe,
    .remove_new = mc_i2c_remove,
    .driver = {
        .name = "morecore-i2c",
        .of_match_table = mc_i2c_match,
    },
};
module_platform_driver(mc_i2c_driver);
MODULE_DESCRIPTION("MoreCore PL open-drain I2C adapter");
MODULE_LICENSE("GPL");
