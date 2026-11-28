package native

import "core:os"
import "core:strings"

// Time zones (spec §20.2) from the host's IANA database, read as Go's time.LoadLocation reads
// it: `$ZONEINFO`, then the usual zoneinfo directories, TZif files (RFC 8536, versions 1–4).
// Loading is a `Clock` input (traced and replayed: the zone's bytes are the result); looking an
// offset up in loaded data is pure. Instants after the last transition follow the file's POSIX
// TZ footer (`CET-1CEST,M3.5.0,M10.5.0/3`), so a zone answers for any year.

@(private)
ZONE_DIRS := [?]string{"/usr/share/zoneinfo", "/usr/lib/zoneinfo", "/usr/share/lib/zoneinfo", "/etc/zoneinfo"}

// A zone name that can only name a file inside a zoneinfo directory.
@(private)
zone_name_ok :: proc(name: string) -> bool {
	if name == "" || name[0] == '/' || strings.contains(name, "..") || strings.contains(name, "\\") do return false
	for c in transmute([]u8)name do if c < 0x20 do return false
	return true
}

@(private)
read_tzif :: proc(path: string, allocator := context.allocator) -> (string, bool) {
	data, err := os.read_entire_file(path, allocator)
	if err != nil || len(data) < 44 || string(data[:4]) != "TZif" do return "", false
	return string(data), true
}

// The bytes of zone `name` (`Europe/Paris`, `UTC`). With `name` empty: the host's zone, from
// `TZ` (a zone name, a file, or a POSIX rule such as `EST5EDT`, given back as `TZ:` and the
// rule) or `/etc/localtime`. False when there is no such zone.
tz_load :: proc(name: string, allocator := context.allocator) -> (data: string, ok: bool) {
	if name == "" {
		tz, has := os.lookup_env("TZ", context.temp_allocator)
		if has {
			tz = strings.trim_prefix(tz, ":")
			if tz == "" || tz == "UTC" || tz == "UTC0" do return "TZ:UTC0", true
			if tz[0] == '/' do return read_tzif(tz, allocator)
			if d, found := tz_load(tz, allocator); found do return d, true
			if _, _, _, valid := posix_tz_parse(tz); valid do return strings.concatenate({"TZ:", tz}, allocator), true
			return "", false
		}
		if d, found := read_tzif("/etc/localtime", allocator); found do return d, true
		return "", false
	}
	if !zone_name_ok(name) do return "", false
	if dir, has := os.lookup_env("ZONEINFO", context.temp_allocator); has && dir != "" {
		if d, found := read_tzif(strings.concatenate({dir, "/", name}, context.temp_allocator), allocator); found do return d, true
	}
	for dir in ZONE_DIRS {
		if d, found := read_tzif(strings.concatenate({dir, "/", name}, context.temp_allocator), allocator); found do return d, true
	}
	if name == "UTC" || name == "Etc/UTC" do return "TZ:UTC0", true // a host without the database
	return "", false
}

@(private)
be32 :: proc(b: string, i: int) -> i64 {
	return i64(i32(u32(b[i]) << 24 | u32(b[i + 1]) << 16 | u32(b[i + 2]) << 8 | u32(b[i + 3])))
}

@(private)
be64 :: proc(b: string, i: int) -> i64 {
	return be32(b, i) << 32 | i64(u32(be32(b, i + 4)))
}

// The offset east of UTC (seconds), abbreviation and daylight-saving flag of zone `data` (from
// tz_load) at `t` seconds since the epoch. Empty or malformed data is UTC.
tz_offset :: proc(data: string, t: i64) -> (offset: i64, abbrev: string, dst: bool) {
	if strings.has_prefix(data, "TZ:") {
		if o, a, d, ok := posix_tz_at(data[3:], t); ok do return o, a, d
		return 0, "UTC", false
	}
	if len(data) < 44 || data[:4] != "TZif" do return 0, "UTC", false
	version := data[4]
	hdr := 0
	tsize := 4
	// counts from the header; any data at all may arrive here (a `Zone` is a plain record), so
	// every count is checked against what the data can hold before it is used
	counts :: proc(b: string, h: int) -> (isut, isstd, leap, timecnt, typecnt, charcnt: int, ok: bool) {
		if h + 44 > len(b) || b[h:h + 4] != "TZif" do return
		isut, isstd, leap = int(be32(b, h + 20)), int(be32(b, h + 24)), int(be32(b, h + 28))
		timecnt, typecnt, charcnt = int(be32(b, h + 32)), int(be32(b, h + 36)), int(be32(b, h + 40))
		lim := len(b)
		ok = isut >= 0 && isstd >= 0 && leap >= 0 && timecnt >= 0 && typecnt >= 0 && charcnt >= 0 && isut <= lim && isstd <= lim && leap <= lim && timecnt <= lim && typecnt <= lim && charcnt <= lim
		return
	}
	isut, isstd, leap, timecnt, typecnt, charcnt, cok := counts(data, 0)
	if !cok do return 0, "UTC", false
	if version >= '2' {
		// skip the 32-bit block: the 64-bit one follows with its own header
		v1 := 44 + timecnt * 4 + timecnt + typecnt * 6 + charcnt + leap * 8 + isstd + isut
		if v1 + 44 > len(data) do return 0, "UTC", false
		hdr = v1
		tsize = 8
		isut, isstd, leap, timecnt, typecnt, charcnt, cok = counts(data, hdr)
		if !cok do return 0, "UTC", false
	}
	times := hdr + 44
	idxs := times + timecnt * tsize
	types := idxs + timecnt
	chars := types + typecnt * 6
	end := chars + charcnt + leap * (tsize + 4) + isstd + isut
	if typecnt == 0 || end > len(data) do return 0, "UTC", false
	ttinfo :: proc(b: string, types, chars, charcnt, k: int) -> (i64, string, bool) {
		at := types + k * 6
		off := be32(b, at)
		isdst := b[at + 4] != 0
		di := int(b[at + 5])
		name := ""
		if di < charcnt {
			e := chars + di
			for e < chars + charcnt && b[e] != 0 do e += 1
			name = b[chars + di:e]
		}
		return off, name, isdst
	}
	time_at :: proc(b: string, times, tsize, i: int) -> i64 {
		return tsize == 8 ? be64(b, times + i * 8) : be32(b, times + i * 4)
	}
	if timecnt == 0 || t < time_at(data, times, tsize, 0) {
		if timecnt == 0 && version >= '2' {
			if footer, ok := tz_footer(data, end); ok {
				if o, a, d, fok := posix_tz_at(footer, t); fok do return o, a, d
			}
		}
		return ttinfo(data, types, chars, charcnt, 0)
	}
	// the last transition at or before t
	lo, hi := 0, timecnt
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if time_at(data, times, tsize, mid) <= t do lo = mid
		else do hi = mid
	}
	if lo == timecnt - 1 && version >= '2' {
		if footer, ok := tz_footer(data, end); ok {
			if o, a, d, fok := posix_tz_at(footer, t); fok do return o, a, d
		}
	}
	k := int(data[idxs + lo])
	if k >= typecnt do return 0, "UTC", false
	return ttinfo(data, types, chars, charcnt, k)
}

@(private)
tz_footer :: proc(data: string, at: int) -> (string, bool) {
	if at >= len(data) || data[at] != '\n' do return "", false
	e := at + 1
	for e < len(data) && data[e] != '\n' do e += 1
	if e >= len(data) || e == at + 1 do return "", false
	return data[at + 1:e], true
}

// ---------------------------------------------------------------- POSIX TZ rules

@(private)
Tz_Rule :: struct {
	kind:  u8, // 'J' (Jn, no leap day), 'D' (n, zero-based with leap day), 'M' (Mm.w.d)
	n, m, w, d: int,
	time:  i64, // seconds after local midnight; may be negative or past 24 h
}

@(private)
Posix_Tz :: struct {
	std, dst:         string,
	std_off, dst_off: i64, // east of UTC
	has_dst:          bool,
	start, end:       Tz_Rule,
}

@(private)
posix_tz_parse :: proc(s: string) -> (tz: Posix_Tz, rest: string, i: int, ok: bool) {
	i = 0
	name :: proc(s: string, i: ^int) -> (string, bool) {
		if i^ < len(s) && s[i^] == '<' {
			j := i^ + 1
			for j < len(s) && s[j] != '>' do j += 1
			if j >= len(s) do return "", false
			n := s[i^ + 1:j]
			i^ = j + 1
			return n, len(n) > 0
		}
		j := i^
		for j < len(s) && ((s[j] >= 'A' && s[j] <= 'Z') || (s[j] >= 'a' && s[j] <= 'z')) do j += 1
		if j - i^ < 3 do return "", false
		n := s[i^:j]
		i^ = j
		return n, true
	}
	// [+-]hh[:mm[:ss]] as seconds
	clock :: proc(s: string, i: ^int) -> (i64, bool) {
		sign: i64 = 1
		if i^ < len(s) && (s[i^] == '+' || s[i^] == '-') {
			if s[i^] == '-' do sign = -1
			i^ += 1
		}
		parts := [3]i64{}
		for k in 0 ..< 3 {
			if k > 0 {
				if i^ >= len(s) || s[i^] != ':' do break
				i^ += 1
			}
			start := i^
			v: i64 = 0
			for i^ < len(s) && s[i^] >= '0' && s[i^] <= '9' {
				v = v * 10 + i64(s[i^] - '0')
				i^ += 1
			}
			if i^ == start do return 0, false
			parts[k] = v
		}
		return sign * (parts[0] * 3600 + parts[1] * 60 + parts[2]), true
	}
	rule :: proc(s: string, i: ^int, clock: proc(s: string, i: ^int) -> (i64, bool)) -> (Tz_Rule, bool) {
		r: Tz_Rule
		num :: proc(s: string, i: ^int) -> (int, bool) {
			start := i^
			v := 0
			for i^ < len(s) && s[i^] >= '0' && s[i^] <= '9' {
				v = v * 10 + int(s[i^] - '0')
				i^ += 1
			}
			return v, i^ > start
		}
		ok: bool
		if i^ < len(s) && s[i^] == 'J' {
			i^ += 1
			r.kind = 'J'
			r.n, ok = num(s, i)
		} else if i^ < len(s) && s[i^] == 'M' {
			i^ += 1
			r.kind = 'M'
			r.m, ok = num(s, i)
			if !ok || i^ >= len(s) || s[i^] != '.' do return r, false
			i^ += 1
			r.w, ok = num(s, i)
			if !ok || i^ >= len(s) || s[i^] != '.' do return r, false
			i^ += 1
			r.d, ok = num(s, i)
			if r.m < 1 || r.m > 12 || r.w < 1 || r.w > 5 || r.d > 6 do return r, false
		} else {
			r.kind = 'D'
			r.n, ok = num(s, i)
		}
		if !ok do return r, false
		r.time = 7200
		if i^ < len(s) && s[i^] == '/' {
			i^ += 1
			r.time, ok = clock(s, i)
			if !ok do return r, false
		}
		return r, true
	}
	n: string
	if n, ok = name(s, &i); !ok do return
	tz.std = n
	off: i64
	if off, ok = clock(s, &i); !ok do return
	tz.std_off = -off // POSIX offsets count west
	if i >= len(s) {
		ok = true
		return
	}
	if n, ok = name(s, &i); !ok do return
	tz.dst = n
	tz.has_dst = true
	tz.dst_off = tz.std_off + 3600
	if i < len(s) && s[i] != ',' {
		if off, ok = clock(s, &i); !ok do return
		tz.dst_off = -off
	}
	if i >= len(s) {
		// no rule: the US rules, as glibc assumes
		tz.start = Tz_Rule{kind = 'M', m = 3, w = 2, d = 0, time = 7200}
		tz.end = Tz_Rule{kind = 'M', m = 11, w = 1, d = 0, time = 7200}
		ok = true
		return
	}
	if s[i] != ',' do return tz, s[i:], i, false
	i += 1
	if tz.start, ok = rule(s, &i, clock); !ok do return
	if i >= len(s) || s[i] != ',' do return tz, "", i, false
	i += 1
	if tz.end, ok = rule(s, &i, clock); !ok do return
	ok = i == len(s)
	return
}

// Days since 1970-01-01 of a proleptic Gregorian date (Hinnant's days_from_civil).
@(private)
days_from_civil :: proc(y, m, d: i64) -> i64 {
	y := m <= 2 ? y - 1 : y
	era := (y >= 0 ? y : y - 399) / 400
	yoe := y - era * 400
	mp := (m + 9) % 12
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

@(private)
is_leap :: proc(y: i64) -> bool {
	return y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
}

// The local instant (seconds since the epoch, as if local time were UTC) a rule names in year y.
@(private)
rule_local :: proc(r: Tz_Rule, y: i64) -> i64 {
	day: i64
	switch r.kind {
	case 'J':
		// 1..365, February 29 never counted
		n := i64(r.n)
		day = days_from_civil(y, 1, 1) + n - 1
		if is_leap(y) && n >= 60 do day += 1
	case 'D':
		day = days_from_civil(y, 1, 1) + i64(r.n)
	case 'M':
		first := days_from_civil(y, i64(r.m), 1)
		wd := (first + 4) %% 7 // 1970-01-01 was a Thursday
		delta := (i64(r.d) - wd) %% 7
		dd := 1 + delta + (i64(r.w) - 1) * 7
		mdays := [12]i64{31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
		dim := mdays[r.m - 1]
		if r.m == 2 && is_leap(y) do dim = 29
		for dd > dim do dd -= 7 // week 5: the last such weekday
		day = first + dd - 1
	}
	return day * 86400 + r.time
}

@(private)
year_of :: proc(t: i64) -> i64 {
	days := t >= 0 ? t / 86400 : (t - 86399) / 86400
	z := days + 719468
	era := (z >= 0 ? z : z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	m := mp < 10 ? mp + 3 : mp - 9
	return m <= 2 ? y + 1 : y
}

@(private)
posix_tz_at :: proc(s: string, t: i64) -> (offset: i64, abbrev: string, dst: bool, ok: bool) {
	tz, _, _, valid := posix_tz_parse(s)
	if !valid do return 0, "", false, false
	if !tz.has_dst do return tz.std_off, tz.std, false, true
	y := year_of(t + tz.std_off)
	// the transitions of y in UTC: DST starts at a standard-time wall clock, ends at a DST one
	start := rule_local(tz.start, y) - tz.std_off
	end := rule_local(tz.end, y) - tz.dst_off
	in_dst := start < end ? (t >= start && t < end) : !(t >= end && t < start)
	if in_dst do return tz.dst_off, tz.dst, true, true
	return tz.std_off, tz.std, false, true
}
