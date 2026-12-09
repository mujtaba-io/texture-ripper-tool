class_name FilterStack
extends RefCounted

enum FilterType {
	BCS = 0,          # Brightness, Contrast, Saturation
	RGBA = 1,         # Individual R, G, B, A multipliers
	COLOR_REDUCE = 2, # PS1-style color quantization
	DITHER = 3        # Ordered Bayer 4x4 dithering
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

	func display_name() -> String:
		match type:
			FilterType.BCS: return "Bright/Sat/Contrast"
			FilterType.RGBA: return "RGBA Channels"
			FilterType.COLOR_REDUCE: return "Color Reduce"
			FilterType.DITHER: return "Dither (Bayer)"
		return "Filter"

	func short_name() -> String:
		match type:
			FilterType.BCS: return "BCS"
			FilterType.RGBA: return "RGBA"
			FilterType.COLOR_REDUCE: return "Reduce"
			FilterType.DITHER: return "Dither"
		return "FX"

	func duplicate_mod() -> FilterModifier:
		var m := FilterModifier.new(type)
		m.enabled = enabled
		m.params = params
		return m

var items: Array[FilterModifier] = []

func duplicate_stack() -> FilterStack:
	var s := FilterStack.new()
	for m in items:
		s.items.append(m.duplicate_mod())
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

func summary_text() -> String:
	var names: PackedStringArray = []
	for m in items:
		if m.enabled:
			names.append(m.short_name())
	if names.is_empty():
		return "None"
	return "%d (%s)" % [names.size(), ", ".join(names)]

static func pack_for_shader(piece_stack: FilterStack, global_stack: FilterStack) -> Dictionary:
	var types: Array[int] = []
	var params: Array[Vector4] = []
	for stack in [piece_stack, global_stack]:
		if stack == null:
			continue
		for m in stack.items:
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

static func apply_to_color(col: Color, px: int, py: int, piece_stack: FilterStack, global_stack: FilterStack) -> Color:
	var r := col.r
	var g := col.g
	var b := col.b
	var a := col.a
	for stack in [piece_stack, global_stack]:
		if stack == null:
			continue
		for m in stack.items:
			if not m.enabled:
				continue
			var p = m.params # :=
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
					var off : float = bayer * p.x / steps
					r = floor(clampf(r + off, 0.0, 1.0) * steps + 0.5) / steps
					g = floor(clampf(g + off, 0.0, 1.0) * steps + 0.5) / steps
					b = floor(clampf(b + off, 0.0, 1.0) * steps + 0.5) / steps
	return Color(r, g, b, a)
