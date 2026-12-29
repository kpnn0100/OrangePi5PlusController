/* SPDX-License-Identifier: GPL-2.0 */
/*
 * State of charge of the ina219_battery driver (BAT-02): plain integer logic, so
 * server/tests/test_battery.py compiles the same code in user space and simulates a pack.
 *
 * On battery: the open-circuit voltage, with the charge counted in between when the capacity is
 * known. With a charger on, the pack's terminals carry the charger's voltage ("full" from the
 * first minute), so the voltage says nothing: the percentage goes on from the last value by the
 * charge counted in, stops at 99 %, and becomes 100 % when the charger stops feeding the pack.
 */
#ifndef INA219_SOC_H
#define INA219_SOC_H

#define SOC_PCT			1000000LL	/* one percent, in the unit of soc_state.soc */
#define SOC_FULL		(100 * SOC_PCT)
#define SOC_CHARGE_MAX		(99 * SOC_PCT)	/* until the charger is done */
#define SOC_SETTLE_MS		60000		/* on battery this long before the voltage counts */
#define SOC_FULL_MS		60000		/* idle at full voltage this long = full */
#define SOC_BLIND_CHARGE_MS	9000000LL	/* capacity unknown: 0 -> 100 % in 2.5 h */

enum soc_mode { SOC_DISCHARGING, SOC_CHARGING, SOC_IDLE, SOC_IS_FULL };

struct soc_state {
	s64 soc;		/* 0..SOC_FULL */
	int discharge_ms;	/* on battery without a break */
	int full_ms;		/* evidence that the charger is done, 0..SOC_FULL_MS */
	bool started, full;
	bool anchored;		/* soc is known, not just guessed from a charger's voltage */
};

struct soc_input {
	s64 i_ua;		/* > 0 discharging */
	int dt_ms;
	s64 soc_v;		/* from the open-circuit voltage, 0..SOC_FULL */
	bool high;		/* the cells are at the full voltage */
	int idle_ma, capacity_mah;
	int restore_pct;	/* the percentage before the reboot, -1 = not known */
};

static inline enum soc_mode soc_step(struct soc_state *s, const struct soc_input *in)
{
	bool dis = in->i_ua >= (s64)in->idle_ma * 1000;
	bool chg = in->i_ua <= -(s64)in->idle_ma * 1000;
	s64 before;

	if (!s->started) {
		s->started = true;
		s->soc = in->soc_v;
		if (!dis && s->soc > SOC_CHARGE_MAX)
			s->soc = SOC_CHARGE_MAX;
	}
	if (!s->anchored && !dis && in->restore_pct >= 0 && in->restore_pct <= 100) {
		s->soc = in->restore_pct * SOC_PCT;
		s->anchored = true;
	}

	/* A finished charger tops up in short pulses: they only slow the evidence down. */
	if (!dis && !chg && in->high)
		s->full_ms += in->dt_ms;
	else
		s->full_ms -= 3 * in->dt_ms;
	s->full_ms = s->full_ms < 0 ? 0 : s->full_ms > SOC_FULL_MS ? SOC_FULL_MS : s->full_ms;
	if (s->full_ms == SOC_FULL_MS)
		s->full = true;
	else if (!s->full_ms)
		s->full = false;

	before = s->soc;
	if (in->capacity_mah > 0)	/* uA * ms / 3.6e6 = uAh; 100 % = 1000 uAh * mAh */
		s->soc -= div_s64(in->i_ua * in->dt_ms, 36 * in->capacity_mah);
	else if (chg)
		s->soc += div_s64(SOC_FULL * in->dt_ms, SOC_BLIND_CHARGE_MS);

	if (dis) {
		if (s->discharge_ms < SOC_SETTLE_MS)
			s->discharge_ms += in->dt_ms;
		if (s->discharge_ms >= SOC_SETTLE_MS) {
			s->soc += div_s64((in->soc_v - s->soc) * in->dt_ms,
					  in->capacity_mah > 0 ? 600000 : 20000);
			s->anchored = true;
		}
	} else {
		s64 max = before > SOC_CHARGE_MAX ? before : SOC_CHARGE_MAX;

		s->discharge_ms = 0;
		if (s->full) {
			s->soc = SOC_FULL;
			s->anchored = true;
		} else if (s->soc > max) {
			s->soc = max;
		}
	}
	s->soc = s->soc < 0 ? 0 : s->soc > SOC_FULL ? SOC_FULL : s->soc;

	if (dis)
		return SOC_DISCHARGING;
	if (s->full)
		return SOC_IS_FULL;
	return chg || in->high ? SOC_CHARGING : SOC_IDLE;
}

#endif
