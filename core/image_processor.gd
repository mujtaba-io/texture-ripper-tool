class_name ImageProcessor
extends RefCounted

static func sobel_grad(bytes: PackedByteArray, w: int, h: int, x: int, y: int) -> float:
	if x <= 0 or x >= w - 1 or y <= 0 or y >= h - 1:
		return 0.0
	var luma := func(px: int, py: int) -> float:
		var idx := (py * w + px) * 4
		return 0.299 * bytes[idx] + 0.587 * bytes[idx + 1] + 0.114 * bytes[idx + 2]
	var gx: float = -luma.call(x - 1, y - 1) + luma.call(x + 1, y - 1) - 2.0 * luma.call(x - 1, y) + 2.0 * luma.call(x + 1, y) - luma.call(x - 1, y + 1) + luma.call(x + 1, y + 1)
	var gy: float = -luma.call(x - 1, y - 1) - 2.0 * luma.call(x, y - 1) - luma.call(x + 1, y - 1) + luma.call(x - 1, y + 1) + 2.0 * luma.call(x, y + 1) + luma.call(x + 1, y + 1)
	return sqrt(gx * gx + gy * gy) * 0.25

static func sample_bytes(bytes: PackedByteArray, w: int, h: int, sx: float, sy: float, use_nearest: bool, out_buf: PackedByteArray, out_idx: int) -> void:
	if use_nearest:
		var ix := clampi(int(floor(sx)), 0, w - 1)
		var iy := clampi(int(floor(sy)), 0, h - 1)
		var si := (iy * w + ix) * 4
		out_buf[out_idx] = bytes[si]
		out_buf[out_idx + 1] = bytes[si + 1]
		out_buf[out_idx + 2] = bytes[si + 2]
		out_buf[out_idx + 3] = bytes[si + 3]
		return

	var fx := sx - 0.5
	var fy := sy - 0.5
	var x0 := int(floor(fx))
	var y0 := int(floor(fy))
	var tx := fx - x0
	var ty := fy - y0
	var cx0 := clampi(x0, 0, w - 1)
	var cx1 := clampi(x0 + 1, 0, w - 1)
	var cy0 := clampi(y0, 0, h - 1)
	var cy1 := clampi(y0 + 1, 0, h - 1)
	var i00 := (cy0 * w + cx0) * 4
	var i10 := (cy0 * w + cx1) * 4
	var i01 := (cy1 * w + cx0) * 4
	var i11 := (cy1 * w + cx1) * 4
	var w00 := (1.0 - tx) * (1.0 - ty)
	var w10 := tx * (1.0 - ty)
	var w01 := (1.0 - tx) * ty
	var w11 := tx * ty
	for c in 4:
		var val := bytes[i00 + c] * w00 + bytes[i10 + c] * w10 + bytes[i01 + c] * w01 + bytes[i11 + c] * w11
		out_buf[out_idx + c] = clampi(int(round(val)), 0, 255)

static func extract_polygon(src: Image, poly: PackedVector2Array, inset_px: float) -> Image:
	var min_v := poly[0]
	var max_v := poly[0]
	for p in poly:
		min_v.x = minf(min_v.x, p.x); min_v.y = minf(min_v.y, p.y)
		max_v.x = maxf(max_v.x, p.x); max_v.y = maxf(max_v.y, p.y)
	var w := src.get_width()
	var h := src.get_height()
	var x0 := clampi(int(floor(min_v.x)), 0, w - 1)
	var y0 := clampi(int(floor(min_v.y)), 0, h - 1)
	var x1 := clampi(int(ceil(max_v.x)), 1, w)
	var y1 := clampi(int(ceil(max_v.y)), 1, h)
	var rw := x1 - x0
	var rh := y1 - y0
	if rw <= 0 or rh <= 0:
		return null

	var src_b := src.get_data()
	var dst_b := PackedByteArray()
	dst_b.resize(rw * rh * 4)
	var t_min_x := rw; var t_min_y := rh
	var t_max_x := -1; var t_max_y := -1

	for py in rh:
		var sy := y0 + py + 0.5
		for px in rw:
			var sx := x0 + px + 0.5
			var pt := Vector2(sx, sy)
			if not Geometry2D.is_point_in_polygon(pt, poly):
				continue
			if inset_px > 0.0:
				var min_d := 1e30
				for i in poly.size():
					var cp := Geometry2D.get_closest_point_to_segment(pt, poly[i], poly[(i + 1) % poly.size()])
					min_d = minf(min_d, pt.distance_to(cp))
				if min_d < inset_px:
					continue
			var si := ((y0 + py) * w + (x0 + px)) * 4
			if src_b[si + 3] == 0:
				continue
			var di := (py * rw + px) * 4
			for c in 4:
				dst_b[di + c] = src_b[si + c]
			t_min_x = mini(t_min_x, px); t_max_x = maxi(t_max_x, px)
			t_min_y = mini(t_min_y, py); t_max_y = maxi(t_max_y, py)

	if t_max_x < t_min_x:
		return null
	var full_img := Image.create_from_data(rw, rh, false, Image.FORMAT_RGBA8, dst_b)
	return full_img.get_region(Rect2i(t_min_x, t_min_y, t_max_x - t_min_x + 1, t_max_y - t_min_y + 1))

static func extract_quad_unwarp(src: Image, quad: PackedVector2Array, inset_px: float, use_nearest: bool) -> Image:
	var sp := GeometryMath.order_quad_corners(quad)
	var out_w := clampi(int(round(maxf(sp[0].distance_to(sp[1]), sp[3].distance_to(sp[2])))), 4, 4096)
	var out_h := clampi(int(round(maxf(sp[0].distance_to(sp[3]), sp[1].distance_to(sp[2])))), 4, 4096)
	var mx := minf(inset_px, out_w * 0.25)
	var my := minf(inset_px, out_h * 0.25)
	var fw := maxi(2, int(round(out_w - 2.0 * mx)))
	var fh := maxi(2, int(round(out_h - 2.0 * my)))

	var dp := PackedVector2Array([Vector2(0, 0), Vector2(out_w, 0), Vector2(out_w, out_h), Vector2(0, out_h)])
	var res := GeometryMath.solve_homography(dp, sp)
	if not res["ok"]:
		return extract_polygon(src, quad, inset_px)
	var H: Array[float] = res["H"]
	var src_b := src.get_data()
	var w := src.get_width()
	var h := src.get_height()
	var out_b := PackedByteArray()
	out_b.resize(fw * fh * 4)

	for y in fh:
		var v := y + 0.5 + my
		for x in fw:
			var u := x + 0.5 + mx
			var denom := H[6] * u + H[7] * v + H[8]
			if absf(denom) < 1e-9:
				continue
			var sx := (H[0] * u + H[1] * v + H[2]) / denom
			var sy := (H[3] * u + H[4] * v + H[5]) / denom
			sample_bytes(src_b, w, h, sx, sy, use_nearest, out_b, (y * fw + x) * 4)

	return Image.create_from_data(fw, fh, false, Image.FORMAT_RGBA8, out_b)

static func extract_curved_coons(src: Image, corners: PackedVector2Array, mids: PackedVector2Array, inset_px: float, use_nearest: bool) -> Image:
	var top_arc := GeometryMath.quad_arc_length(corners[0], mids[0], corners[1])
	var bot_arc := GeometryMath.quad_arc_length(corners[3], mids[2], corners[2])
	var left_arc := GeometryMath.quad_arc_length(corners[0], mids[3], corners[3])
	var right_arc := GeometryMath.quad_arc_length(corners[1], mids[1], corners[2])
	var out_w := clampi(int(round(maxf(top_arc, bot_arc))), 4, 4096)
	var out_h := clampi(int(round(maxf(left_arc, right_arc))), 4, 4096)
	var mx := minf(inset_px, out_w * 0.25)
	var my := minf(inset_px, out_h * 0.25)
	var fw := maxi(2, int(round(out_w - 2.0 * mx)))
	var fh := maxi(2, int(round(out_h - 2.0 * my)))

	var src_b := src.get_data()
	var w := src.get_width()
	var h := src.get_height()
	var out_b := PackedByteArray()
	out_b.resize(fw * fh * 4)
	var inv_w := 1.0 / float(out_w)
	var inv_h := 1.0 / float(out_h)

	for y in fh:
		var v := (y + 0.5 + my) * inv_h
		for x in fw:
			var u := (x + 0.5 + mx) * inv_w
			var sp := GeometryMath.eval_coons_patch(corners, mids, u, v)
			sample_bytes(src_b, w, h, sp.x, sp.y, use_nearest, out_b, (y * fw + x) * 4)

	return Image.create_from_data(fw, fh, false, Image.FORMAT_RGBA8, out_b)

static func auto_fit_curve_mids(img: Image, corners: PackedVector2Array) -> PackedVector2Array:
	var bytes := img.get_data()
	var w := img.get_width()
	var h := img.get_height()
	var mids := PackedVector2Array()
	mids.resize(4)
	for e in 4:
		var a := corners[e]
		var b := corners[(e + 1) & 3]
		var chord_mid := a.lerp(b, 0.5)
		var v := b - a
		var length := v.length()
		if length < 12.0:
			mids[e] = chord_mid
			continue
		var norm := Vector2(-v.y / length, v.x / length)
		var max_search := clampi(int(round(length * 0.28)), 8, 180)
		var best_score := -1.0
		var best_off := 0
		for off in range(-max_search, max_search + 1, 2):
			var cand := chord_mid + norm * float(off)
			var sum_g := 0.0
			var valid := 0
			for s in range(2, 13):
				var pt := GeometryMath.eval_quad_bezier_mid(a, cand, b, float(s) / 14.0)
				var ix := int(round(pt.x))
				var iy := int(round(pt.y))
				if ix > 1 and ix < w - 2 and iy > 1 and iy < h - 2:
					sum_g += sobel_grad(bytes, w, h, ix, iy)
					valid += 1
			if valid > 0:
				var score := (sum_g / valid) / (1.0 + absf(off) * 0.004)
				if score > best_score:
					best_score = score
					best_off = off
		mids[e] = Vector2(clampf(chord_mid.x + norm.x * best_off, 0, w), clampf(chord_mid.y + norm.y * best_off, 0, h))
	return mids

static func export_atlas_png(
	out_path: String,
	pieces: Array[RipperModels.AtlasPiece],
	global_filters: FilterStack,
	atlas_w: int,
	atlas_h: int,
	use_nearest: bool
) -> bool:
	if atlas_w <= 0 or atlas_h <= 0:
		return false
	var out_b := PackedByteArray()
	out_b.resize(atlas_w * atlas_h * 4)

	for p in pieces:
		if not p.valid_h:
			continue
		var p_bytes := p.img.get_data()
		var pw := p.img.get_width()
		var ph := p.img.get_height()
		var x0 := maxi(0, p.bbox.position.x)
		var y0 := maxi(0, p.bbox.position.y)
		var x1 := mini(atlas_w, p.bbox.end.x)
		var y1 := mini(atlas_h, p.bbox.end.y)
		var bw := x1 - x0
		var bh := y1 - y0
		if bw <= 0 or bh <= 0:
			continue
		var H := p.inv_h
		var piece_b := PackedByteArray()
		piece_b.resize(bw * bh * 4)

		for ly in bh:
			var wy := (y0 + ly) + 0.5
			var row_off := ly * bw
			for lx in bw:
				var wx := (x0 + lx) + 0.5
				var w := H[6] * wx + H[7] * wy + H[8]
				if absf(w) < 1e-9:
					continue
				var u := (H[0] * wx + H[1] * wy + H[2]) / w
				var v := (H[3] * wx + H[4] * wy + H[5]) / w
				if u < 0.0 or u > 1.0 or v < 0.0 or v > 1.0:
					continue
				if p.flip_h: u = 1.0 - u
				if p.flip_v: v = 1.0 - v
				var pi := (row_off + lx) * 4
				sample_bytes(p_bytes, pw, ph, u * pw, v * ph, use_nearest, piece_b, pi)

		# Apply piece-level filters (including spatial filters like Unsharp Mask)
		FilterStack.apply_to_buffer(piece_b, bw, bh, x0, y0, p.filters)

		# Alpha-composite piece onto atlas buffer
		for ly in bh:
			var ay := y0 + ly
			var p_row := ly * bw
			var a_row := ay * atlas_w
			for lx in bw:
				var pi := (p_row + lx) * 4
				var sa_byte := piece_b[pi + 3]
				if sa_byte == 0:
					continue
				var sr := piece_b[pi]
				var sg := piece_b[pi + 1]
				var sb := piece_b[pi + 2]
				var di := (a_row + x0 + lx) * 4
				if sa_byte == 255 or out_b[di + 3] == 0:
					out_b[di] = sr; out_b[di + 1] = sg; out_b[di + 2] = sb; out_b[di + 3] = sa_byte
				else:
					var sa := sa_byte / 255.0
					var da := out_b[di + 3] / 255.0
					var oa := sa + da * (1.0 - sa)
					out_b[di] = clampi(int(round((sr * sa + out_b[di] * da * (1.0 - sa)) / oa)), 0, 255)
					out_b[di + 1] = clampi(int(round((sg * sa + out_b[di + 1] * da * (1.0 - sa)) / oa)), 0, 255)
					out_b[di + 2] = clampi(int(round((sb * sa + out_b[di + 2] * da * (1.0 - sa)) / oa)), 0, 255)
					out_b[di + 3] = clampi(int(round(oa * 255.0)), 0, 255)

	# Apply global atlas-level filters across the composited atlas
	FilterStack.apply_to_buffer(out_b, atlas_w, atlas_h, 0, 0, global_filters)

	var out_img := Image.create_from_data(atlas_w, atlas_h, false, Image.FORMAT_RGBA8, out_b)
	return out_img.save_png(out_path) == OK
