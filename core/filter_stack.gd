class_name FilterStack
extends RefCounted

enum FilterType {
	BCS = 0,          # Brightness, Contrast, Saturation
	RGBA = 1,         # Individual R, G, B, A multipliers
	COLOR_REDUCE = 2, # PS1-style color quantization
	DITHER = 3,       # Ordered Bayer 4x4 dithering
	UNSHARP_MASK = 4  # GIMP-style Unsharp Mask (radius, amount, threshold)
}

const MAX_SHADER_FILTERS := 16
const BAYER_4X4 := [
	 0.0,  8.0,  2.0, 10.0,
	12.0,  4.0, 14.0,  6.0,
	 3.0, 11.0,  1.0,  9.0,
	15.0,  7.0, 13.0,  5.0
]

class FilterModifier:
	var type: FilterType
	var enabled := true
	var params := Vector4.ZERO

	func _init(p_type: FilterType = FilterType.BCS) -> void:
		type = p_type
		match type:
			FilterType.BCS:
				params = Vector4(0.0, 1.0, 1.0, 0.0)   # brightness, contrast, saturation
			FilterType.RGBA:
				params = Vector4(1.0, 1.0, 1.0, 1.0)   # r, g, b, a
			FilterType.COLOR_REDUCE:
				params = Vector4(8.0, 0.0, 0.0, 0.0)   # levels (2..64)
			FilterType.DITHER:
				params = Vector4(0.6, 16.0, 1.0, 0.0)  # strength, levels, scale
			FilterType.UNSHARP_MASK:
				params = Vector4(2.0, 0.8, 0.0, 0.0)   # radius (sigma), amount, threshold

	func display_name() -> String:
		match type:
			FilterType.BCS: return "Bright/Sat/Contrast"
			FilterType.RGBA: return "RGBA Channels"
			FilterType.COLOR_REDUCE: return "Color Reduce"
			FilterType.DITHER: return "Dither (Bayer)"
			FilterType.UNSHARP_MASK: return "Unsharp Mask"
		return "Filter"

	func short_name() -> String:
		match type:
			FilterType.BCS: return "BCS"
			FilterType.RGBA: return "RGBA"
			FilterType.COLOR_REDUCE: return "Reduce"
			FilterType.DITHER: return "Dither"
			FilterType.UNSHARP_MASK: return "Unsharp"
		return "FX"

	func duplicate_mod() -> FilterModifier:
		var m := FilterModifier.new(type)
		m.enabled = enabled
		m.params = params
		return m

	func to_dict() -> Dictionary:
		return {
			"type": int(type),
			"type_name": FilterStack.type_to_name(type),
			"enabled": enabled,
			"params": [params.x, params.y, params.z, params.w]
		}

	static func from_dict(d: Dictionary) -> FilterModifier:
		var parsed_type := -1
		if d.has("type_name") and d["type_name"] is String:
			parsed_type = FilterStack.name_to_type(d["type_name"])
		if parsed_type < 0 and d.has("type"):
			var raw_t := int(d["type"])
			if raw_t >= 0 and raw_t <= int(FilterType.UNSHARP_MASK):
				parsed_type = raw_t
		if parsed_type < 0:
			return null
		var m := FilterModifier.new(parsed_type as FilterType)
		m.enabled = bool(d.get("enabled", true))
		var p = d.get("params", null)
		if p is Array and p.size() >= 4:
			m.params = Vector4(float(p[0]), float(p[1]), float(p[2]), float(p[3]))
		return m

static func type_to_name(t: FilterType) -> String:
	match t:
		FilterType.BCS: return "BCS"
		FilterType.RGBA: return "RGBA"
		FilterType.COLOR_REDUCE: return "COLOR_REDUCE"
		FilterType.DITHER: return "DITHER"
		FilterType.UNSHARP_MASK: return "UNSHARP_MASK"
	return ""

static func name_to_type(n: String) -> int:
	match n:
		"BCS": return int(FilterType.BCS)
		"RGBA": return int(FilterType.RGBA)
		"COLOR_REDUCE": return int(FilterType.COLOR_REDUCE)
		"DITHER": return int(FilterType.DITHER)
		"UNSHARP_MASK": return int(FilterType.UNSHARP_MASK)
	return -1

var items: Array[FilterModifier] = []

func duplicate_stack() -> FilterStack:
	var s := FilterStack.new()
	for m in items:
		s.items.append(m.duplicate_mod())
	return s

func to_array() -> Array:
	var out: Array = []
	for m in items:
		out.append(m.to_dict())
	return out

static func from_array(arr: Array) -> FilterStack:
	var s := FilterStack.new()
	for entry in arr:
		if entry is Dictionary:
			var m := FilterModifier.from_dict(entry)
			if m != null:
				s.items.append(m)
	return s

func add_filter(type: FilterType) -> FilterModifier:
	var m := FilterModifier.new(type)
	items.append(m)
	return m

func remove_at(idx: int) -> void:
	if idx >= 0 and idx < items.size():
		items.remove_at(idx)

func active_count() -> int:
	var c := 0
	for m in items:
		if m.enabled:
			c += 1
	return c

func has_active_type(t: FilterType) -> bool:
	for m in items:
		if m.enabled and m.type == t:
			return true
	return false

func summary_text() -> String:
	var names: PackedStringArray = []
	for m in items:
		if m.enabled:
			names.append(m.short_name())
	if names.is_empty():
		return "None"
	return "%d (%s)" % [names.size(), ", ".join(names)]

static func pack_list_for_shader(mods: Array[FilterModifier]) -> Dictionary:
	var types: Array[int] = []
	var params: Array[Vector4] = []
	for m in mods:
		if not m.enabled:
			continue
		if types.size() >= MAX_SHADER_FILTERS:
			break
		types.append(int(m.type))
		params.append(m.params)
	var count := types.size()
	while types.size() < MAX_SHADER_FILTERS:
		types.append(0)
		params.append(Vector4.ZERO)
	return {"count": count, "types": types, "params": params}

static func pack_for_shader(piece_stack: FilterStack, global_stack: FilterStack) -> Dictionary:
	var combined: Array[FilterModifier] = []
	for stack in [piece_stack, global_stack]:
		if stack == null:
			continue
		for m in stack.items:
			if m.enabled:
				combined.append(m)
	return pack_list_for_shader(combined)

static func apply_point_list_to_color(col: Color, px: int, py: int, mods: Array[FilterModifier]) -> Color:
	var r := col.r
	var g := col.g
	var b := col.b
	var a := col.a
	for m in mods:
		if not m.enabled:
			continue
		var p: Vector4 = m.params
		match m.type:
			FilterType.BCS:
				r += p.x; g += p.x; b += p.x
				r = (r - 0.5) * p.y + 0.5
				g = (g - 0.5) * p.y + 0.5
				b = (b - 0.5) * p.y + 0.5
				var luma := r * 0.299 + g * 0.587 + b * 0.114
				r = clampf(lerpf(luma, r, p.z), 0.0, 1.0)
				g = clampf(lerpf(luma, g, p.z), 0.0, 1.0)
				b = clampf(lerpf(luma, b, p.z), 0.0, 1.0)
			FilterType.RGBA:
				r = clampf(r * p.x, 0.0, 1.0)
				g = clampf(g * p.y, 0.0, 1.0)
				b = clampf(b * p.z, 0.0, 1.0)
				a = clampf(a * p.w, 0.0, 1.0)
			FilterType.COLOR_REDUCE:
				var steps := maxf(1.0, p.x - 1.0)
				r = floor(r * steps + 0.5) / steps
				g = floor(g * steps + 0.5) / steps
				b = floor(b * steps + 0.5) / steps
			FilterType.DITHER:
				var scale := maxi(1, int(round(p.z)))
				var bx := (px / scale) & 3
				var by := (py / scale) & 3
				var bayer: float = (BAYER_4X4[by * 4 + bx] + 0.5) / 16.0 - 0.5
				var steps := maxf(1.0, p.y - 1.0)
				var off: float = bayer * p.x / steps
				r = floor(clampf(r + off, 0.0, 1.0) * steps + 0.5) / steps
				g = floor(clampf(g + off, 0.0, 1.0) * steps + 0.5) / steps
				b = floor(clampf(b + off, 0.0, 1.0) * steps + 0.5) / steps
	return Color(r, g, b, a)

static func apply_to_color(col: Color, px: int, py: int, piece_stack: FilterStack, global_stack: FilterStack) -> Color:
	var combined: Array[FilterModifier] = []
	for stack in [piece_stack, global_stack]:
		if stack == null:
			continue
		for m in stack.items:
			if m.enabled:
				combined.append(m)
	return apply_point_list_to_color(col, px, py, combined)

static func apply_to_buffer(buf: PackedByteArray, w: int, h: int, origin_x: int, origin_y: int, stack: FilterStack) -> void:
	if stack == null or w <= 0 or h <= 0 or stack.active_count() == 0:
		return

	var pending_point: Array[FilterModifier] = []
	for m in stack.items:
		if not m.enabled:
			continue
		if m.type == FilterType.UNSHARP_MASK:
			if not pending_point.is_empty():
				_apply_point_mods_to_buffer(buf, w, h, origin_x, origin_y, pending_point)
				pending_point.clear()
			_apply_unsharp_mask_buffer(buf, w, h, m.params.x, m.params.y, m.params.z)
		else:
			pending_point.append(m)

	if not pending_point.is_empty():
		_apply_point_mods_to_buffer(buf, w, h, origin_x, origin_y, pending_point)

static func _apply_point_mods_to_buffer(buf: PackedByteArray, w: int, h: int, origin_x: int, origin_y: int, mods: Array[FilterModifier]) -> void:
	var inv_255 := 1.0 / 255.0
	for y in h:
		var ay := origin_y + y
		var row_off := y * w
		for x in w:
			var idx := (row_off + x) * 4
			if buf[idx + 3] == 0:
				continue
			var col := Color(buf[idx] * inv_255, buf[idx + 1] * inv_255, buf[idx + 2] * inv_255, buf[idx + 3] * inv_255)
			col = apply_point_list_to_color(col, origin_x + x, ay, mods)
			buf[idx] = clampi(int(round(col.r * 255.0)), 0, 255)
			buf[idx + 1] = clampi(int(round(col.g * 255.0)), 0, 255)
			buf[idx + 2] = clampi(int(round(col.b * 255.0)), 0, 255)
			buf[idx + 3] = clampi(int(round(col.a * 255.0)), 0, 255)

static func _apply_unsharp_mask_buffer(buf: PackedByteArray, w: int, h: int, radius: float, amount: float, threshold: float) -> void:
	if amount <= 0.0001 or radius <= 0.05 or w <= 0 or h <= 0:
		return

	var k := clampi(int(ceil(radius * 3.0)), 1, 32)
	var klen := k * 2 + 1
	var weights := PackedFloat32Array()
	weights.resize(klen)
	var inv_2s2 := 1.0 / (2.0 * radius * radius)
	var w_sum := 0.0
	for i in range(-k, k + 1):
		var wt := exp(-float(i * i) * inv_2s2)
		weights[i + k] = wt
		w_sum += wt
	var inv_w_sum := 1.0 / maxf(w_sum, 1e-6)
	var inv_255 := 1.0 / 255.0

	# Pass 1: Horizontal alpha-weighted Gaussian blur -> straight RGB + normalized blurred alpha
	var h_buf := PackedFloat32Array()
	h_buf.resize(w * h * 4)
	for y in h:
		var row_off := y * w
		for x in w:
			var sr := 0.0
			var sg := 0.0
			var sb := 0.0
			var sa := 0.0
			for i in range(-k, k + 1):
				var sx := clampi(x + i, 0, w - 1)
				var si := (row_off + sx) * 4
				var a := buf[si + 3] * inv_255
				if a <= 0.0:
					continue
				var wt := weights[i + k] * a
				sr += buf[si] * inv_255 * wt
				sg += buf[si + 1] * inv_255 * wt
				sb += buf[si + 2] * inv_255 * wt
				sa += wt
			var hi := (row_off + x) * 4
			if sa > 1e-6:
				var inv_sa := 1.0 / sa
				h_buf[hi] = sr * inv_sa
				h_buf[hi + 1] = sg * inv_sa
				h_buf[hi + 2] = sb * inv_sa
				h_buf[hi + 3] = sa * inv_w_sum
			else:
				h_buf[hi] = 0.0
				h_buf[hi + 1] = 0.0
				h_buf[hi + 2] = 0.0
				h_buf[hi + 3] = 0.0

	# Pass 2: Vertical alpha-weighted Gaussian blur + Unsharp Mask combine
	for y in h:
		var row_off := y * w
		for x in w:
			var dst := (row_off + x) * 4
			if buf[dst + 3] == 0:
				continue
			var sr := 0.0
			var sg := 0.0
			var sb := 0.0
			var sa := 0.0
			for j in range(-k, k + 1):
				var sy := clampi(y + j, 0, h - 1)
				var hi := (sy * w + x) * 4
				var ha := h_buf[hi + 3]
				if ha <= 0.0:
					continue
				var wt := weights[j + k] * ha
				sr += h_buf[hi] * wt
				sg += h_buf[hi + 1] * wt
				sb += h_buf[hi + 2] * wt
				sa += wt
			if sa <= 1e-6:
				continue
			var inv_sa := 1.0 / sa
			var br := sr * inv_sa
			var bg := sg * inv_sa
			var bb := sb * inv_sa
			var orig_r := buf[dst] * inv_255
			var orig_g := buf[dst + 1] * inv_255
			var orig_b := buf[dst + 2] * inv_255
			var dr := orig_r - br
			var dg := orig_g - bg
			var db := orig_b - bb
			if absf(dr) < threshold:
				dr = 0.0
			if absf(dg) < threshold:
				dg = 0.0
			if absf(db) < threshold:
				db = 0.0
			buf[dst] = clampi(int(round(clampf(orig_r + amount * dr, 0.0, 1.0) * 255.0)), 0, 255)
			buf[dst + 1] = clampi(int(round(clampf(orig_g + amount * dg, 0.0, 1.0) * 255.0)), 0, 255)
			buf[dst + 2] = clampi(int(round(clampf(orig_b + amount * db, 0.0, 1.0) * 255.0)), 0, 255)
