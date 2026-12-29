// SPDX-License-Identifier: GPL-2.0
/*
 * ina219_battery - a battery pack measured by a TI INA219 current/voltage monitor, shown to
 * Linux as a standard battery (power_supply class, BAT-01..04 of Arstro Remote).
 *
 * The INA219 sits in the pack's positive lead: battery+ on VIN+, the load (and the charger's
 * output) on VIN-. Every second the driver reads the shunt and bus voltages and publishes
 *
 *   /sys/class/power_supply/BAT0   status, voltage_now, current_now, power_now, capacity (%),
 *                                  charge_* / energy_* / time_to_* when the capacity is known
 *   /sys/class/power_supply/AC0    online: an external supply feeds the system (not discharging)
 *
 * so UPower and the desktop's battery indicator, and any program that reads power_supply,
 * see it like a laptop battery.
 *
 * Percentage: ina219_soc.h. On battery from the open-circuit voltage (the measured voltage
 * corrected by current x pack resistance, looked up in a Li-ion curve) and the charge counted out;
 * with a charger on only from the charge counted in, never from the voltage. restore_pct gives the
 * driver the percentage from before a reboot (arstro-battery.service writes it).
 *
 * Device tree (an overlay on the I2C bus):  battery@40 { compatible = "arstro,ina219-battery";
 *     reg = <0x40>; shunt-resistor = <100000>; };   - the shunt in micro-ohms (default 0.1 ohm).
 * Pack settings are module parameters, live in /sys/module/ina219_battery/parameters/ and kept
 * in /etc/modprobe.d/arstro-battery.conf (`./install.sh --battery --capacity 3000` changes them).
 */
#include <linux/delay.h>
#include <linux/i2c.h>
#include <linux/jiffies.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/power_supply.h>
#include <linux/version.h>
#include <linux/workqueue.h>

#include "ina219_soc.h"

#define INA219_CONFIG		0x00
#define INA219_SHUNT		0x01
#define INA219_BUS		0x02
/* 32 V bus range, +-320 mV shunt range, 128-sample averaging on both ADCs, continuous */
#define INA219_CONFIG_VALUE	0x3fff
#define INA219_RESET		0x8000

static unsigned int cells = 4;
module_param(cells, uint, 0644);
MODULE_PARM_DESC(cells, "cells in series (default 4)");

static unsigned int capacity_mah;
module_param(capacity_mah, uint, 0644);
MODULE_PARM_DESC(capacity_mah, "pack capacity in mAh; 0 = unknown (percentage from the voltage only)");

static bool reverse;
module_param(reverse, bool, 0644);
MODULE_PARM_DESC(reverse, "the shunt is wired the other way round (discharge reads negative)");

static unsigned int pack_mohm = 150;
module_param(pack_mohm, uint, 0644);
MODULE_PARM_DESC(pack_mohm, "pack + wiring resistance in milliohms, for the open-circuit voltage (default 150)");

static unsigned int idle_ma = 30;
module_param(idle_ma, uint, 0644);
MODULE_PARM_DESC(idle_ma, "below this current the pack counts as idle (default 30 mA)");

static unsigned int full_cell_mv = 4150;
module_param(full_cell_mv, uint, 0644);
MODULE_PARM_DESC(full_cell_mv, "idle cell voltage that counts as full (default 4150 mV)");

static int restore_pct = -1;
module_param(restore_pct, int, 0644);
MODULE_PARM_DESC(restore_pct, "percentage before the reboot, used when the driver starts with a charger on (-1 = not known)");

#define POLL_MS		1000
#define NOMINAL_CELL_MV	3700

/* Li-ion (NMC/LCO) open-circuit voltage per cell -> state of charge */
static const struct { int mv, pct; } ocv_table[] = {
	{ 3000, 0 }, { 3300, 2 }, { 3450, 5 }, { 3550, 8 }, { 3620, 12 }, { 3680, 20 },
	{ 3730, 30 }, { 3770, 40 }, { 3810, 50 }, { 3860, 60 }, { 3920, 70 }, { 3990, 80 },
	{ 4070, 90 }, { 4130, 95 }, { 4200, 100 },
};

struct ina219_battery {
	struct i2c_client *client;
	struct power_supply *bat, *ac;
	struct delayed_work work;
	struct mutex lock;
	u32 shunt_uohm;
	bool have_sample, failed;
	ktime_t last;
	/* last sample */
	int voltage_uv;		/* battery side (VIN+) */
	int current_ua;		/* > 0 discharging */
	int soc_mpct;		/* 0..100000 */
	struct soc_state soc;
	int status;
};

static int ocv_to_mpct(int cell_mv)
{
	int i;

	if (cell_mv <= ocv_table[0].mv)
		return 0;
	for (i = 1; i < ARRAY_SIZE(ocv_table); i++) {
		if (cell_mv <= ocv_table[i].mv) {
			int dv = ocv_table[i].mv - ocv_table[i - 1].mv;
			int dp = ocv_table[i].pct - ocv_table[i - 1].pct;

			return ocv_table[i - 1].pct * 1000 +
			       (cell_mv - ocv_table[i - 1].mv) * dp * 1000 / dv;
		}
	}
	return 100000;
}

static int ina219_read(struct ina219_battery *b, u8 reg)
{
	return i2c_smbus_read_word_swapped(b->client, reg);
}

static void ina219_sample(struct ina219_battery *b)
{
	int shunt, bus, n = cells ? cells : 1;
	static const int statuses[] = {
		[SOC_DISCHARGING] = POWER_SUPPLY_STATUS_DISCHARGING,
		[SOC_CHARGING] = POWER_SUPPLY_STATUS_CHARGING,
		[SOC_IDLE] = POWER_SUPPLY_STATUS_NOT_CHARGING,
		[SOC_IS_FULL] = POWER_SUPPLY_STATUS_FULL,
	};
	struct soc_input in;
	s64 i_ua;
	int v_uv, cell_ocv_mv, status, old_status, old_pct;
	ktime_t now = ktime_get();

	shunt = ina219_read(b, INA219_SHUNT);
	bus = ina219_read(b, INA219_BUS);
	if (shunt < 0 || bus < 0) {
		if (!b->failed)
			dev_warn(&b->client->dev, "INA219 does not answer (%d) - check the wiring\n",
				 shunt < 0 ? shunt : bus);
		mutex_lock(&b->lock);
		b->failed = true;
		mutex_unlock(&b->lock);
		power_supply_changed(b->bat);
		return;
	}
	if (b->failed)
		dev_info(&b->client->dev, "INA219 answers again\n");

	/* shunt: signed, 10 uV per bit; bus: bits 15..3, 4 mV per bit (measured at VIN-) */
	i_ua = div_s64((s64)(s16)shunt * 10 * 1000000, b->shunt_uohm);
	v_uv = ((bus >> 3) * 4) * 1000 + (s16)shunt * 10;	/* VIN+ = VIN- + shunt voltage */
	if (reverse)
		i_ua = -i_ua;

	cell_ocv_mv = (int)div_s64((s64)v_uv + div_s64(i_ua * pack_mohm, 1000), 1000) / n;
	in.i_ua = i_ua;
	in.soc_v = (s64)ocv_to_mpct(cell_ocv_mv) * (SOC_PCT / 1000);
	in.high = cell_ocv_mv >= (int)full_cell_mv;
	in.idle_ma = idle_ma;
	in.capacity_mah = capacity_mah;
	in.restore_pct = restore_pct;

	mutex_lock(&b->lock);
	old_status = b->have_sample ? b->status : -1;
	old_pct = b->soc_mpct / 1000;
	in.dt_ms = b->have_sample ? (int)min_t(s64, ktime_ms_delta(now, b->last), 10000) : 0;
	status = statuses[soc_step(&b->soc, &in)];
	b->soc_mpct = (int)div_s64(b->soc.soc, SOC_PCT / 1000);
	b->voltage_uv = v_uv;
	b->current_ua = (int)i_ua;
	b->status = status;
	b->last = now;
	b->have_sample = true;
	b->failed = false;
	mutex_unlock(&b->lock);

	if (old_status != status || old_pct != b->soc_mpct / 1000) {
		power_supply_changed(b->bat);
		if ((old_status == POWER_SUPPLY_STATUS_DISCHARGING) !=
		    (status == POWER_SUPPLY_STATUS_DISCHARGING))
			power_supply_changed(b->ac);
	}
}

static void ina219_work(struct work_struct *work)
{
	struct ina219_battery *b = container_of(work, struct ina219_battery, work.work);

	ina219_sample(b);
	schedule_delayed_work(&b->work, msecs_to_jiffies(POLL_MS));
}

static enum power_supply_property bat_props[] = {
	POWER_SUPPLY_PROP_STATUS,
	POWER_SUPPLY_PROP_PRESENT,
	POWER_SUPPLY_PROP_TECHNOLOGY,
	POWER_SUPPLY_PROP_VOLTAGE_NOW,
	POWER_SUPPLY_PROP_CURRENT_NOW,
	POWER_SUPPLY_PROP_POWER_NOW,
	POWER_SUPPLY_PROP_CAPACITY,
	POWER_SUPPLY_PROP_CAPACITY_LEVEL,
	POWER_SUPPLY_PROP_VOLTAGE_MAX_DESIGN,
	POWER_SUPPLY_PROP_VOLTAGE_MIN_DESIGN,
	POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN,
	POWER_SUPPLY_PROP_CHARGE_FULL,
	POWER_SUPPLY_PROP_CHARGE_NOW,
	POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN,
	POWER_SUPPLY_PROP_ENERGY_FULL,
	POWER_SUPPLY_PROP_ENERGY_NOW,
	POWER_SUPPLY_PROP_TIME_TO_EMPTY_NOW,
	POWER_SUPPLY_PROP_TIME_TO_FULL_NOW,
	POWER_SUPPLY_PROP_SCOPE,
	POWER_SUPPLY_PROP_MODEL_NAME,
	POWER_SUPPLY_PROP_MANUFACTURER,
};

static int bat_get(struct power_supply *psy, enum power_supply_property psp,
		   union power_supply_propval *val)
{
	struct ina219_battery *b = power_supply_get_drvdata(psy);
	int n = cells ? cells : 1, ret = 0;
	s64 full_uah = (s64)capacity_mah * 1000;
	s64 now_uah, i;

	switch (psp) {
	case POWER_SUPPLY_PROP_TECHNOLOGY:
		val->intval = POWER_SUPPLY_TECHNOLOGY_LION;
		return 0;
	case POWER_SUPPLY_PROP_VOLTAGE_MAX_DESIGN:
		val->intval = n * 4200000;
		return 0;
	case POWER_SUPPLY_PROP_VOLTAGE_MIN_DESIGN:
		val->intval = n * 3000000;
		return 0;
	case POWER_SUPPLY_PROP_SCOPE:
		val->intval = POWER_SUPPLY_SCOPE_SYSTEM;
		return 0;
	case POWER_SUPPLY_PROP_MODEL_NAME:
		val->strval = "INA219 battery";
		return 0;
	case POWER_SUPPLY_PROP_MANUFACTURER:
		val->strval = "Arstro";
		return 0;
	default:
		break;
	}

	mutex_lock(&b->lock);
	if (psp == POWER_SUPPLY_PROP_PRESENT) {
		val->intval = b->have_sample && !b->failed;
		goto out;
	}
	if (!b->have_sample || b->failed) {
		if (psp == POWER_SUPPLY_PROP_STATUS)
			val->intval = POWER_SUPPLY_STATUS_UNKNOWN;
		else
			ret = -ENODATA;
		goto out;
	}
	now_uah = div_s64(full_uah * b->soc_mpct, 100000);
	i = b->current_ua;
	switch (psp) {
	case POWER_SUPPLY_PROP_STATUS:
		val->intval = b->status;
		break;
	case POWER_SUPPLY_PROP_VOLTAGE_NOW:
		val->intval = b->voltage_uv;
		break;
	case POWER_SUPPLY_PROP_CURRENT_NOW:	/* negative while discharging (ABI) */
		val->intval = -b->current_ua;
		break;
	case POWER_SUPPLY_PROP_POWER_NOW:
		val->intval = (int)div_s64((s64)b->voltage_uv * abs(b->current_ua), 1000000);
		break;
	case POWER_SUPPLY_PROP_CAPACITY:
		val->intval = (b->soc_mpct + 500) / 1000;
		break;
	case POWER_SUPPLY_PROP_CAPACITY_LEVEL:
		val->intval = b->status == POWER_SUPPLY_STATUS_FULL ? POWER_SUPPLY_CAPACITY_LEVEL_FULL :
			      b->soc_mpct < 5000 ? POWER_SUPPLY_CAPACITY_LEVEL_CRITICAL :
			      b->soc_mpct < 15000 ? POWER_SUPPLY_CAPACITY_LEVEL_LOW :
			      b->soc_mpct > 95000 ? POWER_SUPPLY_CAPACITY_LEVEL_HIGH :
			      POWER_SUPPLY_CAPACITY_LEVEL_NORMAL;
		break;
	case POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN:
	case POWER_SUPPLY_PROP_CHARGE_FULL:
		if (!full_uah)
			ret = -ENODATA;
		val->intval = (int)full_uah;
		break;
	case POWER_SUPPLY_PROP_CHARGE_NOW:
		if (!full_uah)
			ret = -ENODATA;
		val->intval = (int)now_uah;
		break;
	case POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN:
	case POWER_SUPPLY_PROP_ENERGY_FULL:
		if (!full_uah)
			ret = -ENODATA;
		val->intval = (int)div_s64(full_uah * n * NOMINAL_CELL_MV, 1000);
		break;
	case POWER_SUPPLY_PROP_ENERGY_NOW:
		if (!full_uah)
			ret = -ENODATA;
		val->intval = (int)div_s64(now_uah * n * NOMINAL_CELL_MV, 1000);
		break;
	case POWER_SUPPLY_PROP_TIME_TO_EMPTY_NOW:
		if (!full_uah || b->status != POWER_SUPPLY_STATUS_DISCHARGING)
			ret = -ENODATA;
		else
			val->intval = (int)div_s64(now_uah * 3600, (s32)i);
		break;
	case POWER_SUPPLY_PROP_TIME_TO_FULL_NOW:
		if (!full_uah || b->status != POWER_SUPPLY_STATUS_CHARGING || i >= 0)
			ret = -ENODATA;
		else
			val->intval = (int)div_s64((full_uah - now_uah) * 3600, (s32)-i);
		break;
	default:
		ret = -EINVAL;
	}
out:
	mutex_unlock(&b->lock);
	return ret;
}

static enum power_supply_property ac_props[] = { POWER_SUPPLY_PROP_ONLINE };

static int ac_get(struct power_supply *psy, enum power_supply_property psp,
		  union power_supply_propval *val)
{
	struct ina219_battery *b = power_supply_get_drvdata(psy);

	if (psp != POWER_SUPPLY_PROP_ONLINE)
		return -EINVAL;
	mutex_lock(&b->lock);
	val->intval = b->have_sample && !b->failed && b->status != POWER_SUPPLY_STATUS_DISCHARGING;
	mutex_unlock(&b->lock);
	return 0;
}

static const struct power_supply_desc bat_desc = {
	.name = "BAT0",
	.type = POWER_SUPPLY_TYPE_BATTERY,
	.properties = bat_props,
	.num_properties = ARRAY_SIZE(bat_props),
	.get_property = bat_get,
};

static const struct power_supply_desc ac_desc = {
	.name = "AC0",
	.type = POWER_SUPPLY_TYPE_MAINS,
	.properties = ac_props,
	.num_properties = ARRAY_SIZE(ac_props),
	.get_property = ac_get,
};

static char *ac_supplied_to[] = { "BAT0" };

static void ina219_stop(void *data)
{
	struct ina219_battery *b = data;

	cancel_delayed_work_sync(&b->work);
}

static int ina219_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct power_supply_config cfg = {};
	struct ina219_battery *b;
	int ret;

	b = devm_kzalloc(dev, sizeof(*b), GFP_KERNEL);
	if (!b)
		return -ENOMEM;
	b->client = client;
	mutex_init(&b->lock);
	b->shunt_uohm = 100000;
	of_property_read_u32(dev->of_node, "shunt-resistor", &b->shunt_uohm);
	if (!b->shunt_uohm)
		return dev_err_probe(dev, -EINVAL, "shunt-resistor must not be 0\n");

	ret = i2c_smbus_write_word_swapped(client, INA219_CONFIG, INA219_RESET);
	if (ret < 0)
		return dev_err_probe(dev, ret, "no INA219 at 0x%02x\n", client->addr);
	usleep_range(1000, 2000);
	ret = i2c_smbus_write_word_swapped(client, INA219_CONFIG, INA219_CONFIG_VALUE);
	if (ret < 0)
		return dev_err_probe(dev, ret, "cannot configure the INA219\n");

	cfg.drv_data = b;
	cfg.of_node = dev->of_node;
	b->bat = devm_power_supply_register(dev, &bat_desc, &cfg);
	if (IS_ERR(b->bat))
		return dev_err_probe(dev, PTR_ERR(b->bat), "cannot register the battery\n");
	cfg.of_node = NULL;
	cfg.supplied_to = ac_supplied_to;
	cfg.num_supplicants = ARRAY_SIZE(ac_supplied_to);
	b->ac = devm_power_supply_register(dev, &ac_desc, &cfg);
	if (IS_ERR(b->ac))
		return dev_err_probe(dev, PTR_ERR(b->ac), "cannot register the external supply\n");

	INIT_DELAYED_WORK(&b->work, ina219_work);
	ret = devm_add_action_or_reset(dev, ina219_stop, b);
	if (ret)
		return ret;
	ina219_sample(b);
	schedule_delayed_work(&b->work, msecs_to_jiffies(POLL_MS));
	dev_info(dev, "battery: %u cells, %u mAh, shunt %u uohm%s\n", cells, capacity_mah,
		 b->shunt_uohm, reverse ? ", reversed" : "");
	return 0;
}

static const struct of_device_id ina219_battery_of[] = {
	{ .compatible = "arstro,ina219-battery" },
	{ }
};
MODULE_DEVICE_TABLE(of, ina219_battery_of);

static const struct i2c_device_id ina219_battery_id[] = {
	{ "ina219-battery", 0 },
	{ }
};
MODULE_DEVICE_TABLE(i2c, ina219_battery_id);

static struct i2c_driver ina219_battery_driver = {
	.driver = {
		.name = "ina219-battery",
		.of_match_table = ina219_battery_of,
	},
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 3, 0)
	.probe = ina219_probe,
#else
	.probe_new = ina219_probe,
#endif
	.id_table = ina219_battery_id,
};
module_i2c_driver(ina219_battery_driver);

MODULE_DESCRIPTION("Battery pack measured by an INA219, as a power_supply");
MODULE_AUTHOR("Arstro Remote");
MODULE_LICENSE("GPL");
