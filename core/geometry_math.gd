class_name GeometryMath
extends RefCounted

const MIN_POT := 16
const MAX_POT := 8192

static func next_pow2(v: int) -> int:
	if v <= MIN_POT:
		return MIN_POT
	var p := 1
	while p < v and p < MAX_POT:
		p <<= 1
	return p

static func cross_2d(o: Vector2, a: Vector2, b: Vector2) -> float:
	return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)

static func is_convex_quad(q: PackedVector2Array) -> bool:
	var s := 0.0
	for i in 4:
		var c := cross_2d(q[i], q[(i + 1) & 3], q[(i + 2) & 3])
		if absf(c) < 1.0:
			return false
		if s == 0.0:
			s = c
		elif (c > 0.0) != (s > 0.0):
			return false
	return true

static func eval_quad_bezier_mid(a: Vector2, mid: Vector2, b: Vector2, t: float) -> Vector2:
	var ctrl := 2.0 * mid - 0.5 * (a + b)
	var omt := 1.0 - t
	return (omt * omt) * a + (2.0 * omt * t) * ctrl + (t * t) * b

static func quad_arc_length(a: Vector2, mid: Vector2, b: Vector2, steps := 28) -> float:
	var length := 0.0
	var prev := a
	for i in range(1, steps + 1):
		var cur := eval_quad_bezier_mid(a, mid, b, float(i) / float(steps))
		length += prev.distance_to(cur)
		prev = cur
	return length

static func eval_coons_patch(corners: PackedVector2Array, mids: PackedVector2Array, u: float, v: float) -> Vector2:
	var top_p := eval_quad_bezier_mid(corners[0], mids[0], corners[1], u)
	var bot_p := eval_quad_bezier_mid(corners[3], mids[2], corners[2], u)
	var left_p := eval_quad_bezier_mid(corners[0], mids[3], corners[3], v)
	var right_p := eval_quad_bezier_mid(corners[1], mids[1], corners[2], v)
	var omu := 1.0 - u
	var omv := 1.0 - v
	var b := omu * omv * corners[0] + u * omv * corners[1] + u * v * corners[2] + omu * v * corners[3]
	return omv * top_p + v * bot_p + omu * left_p + u * right_p - b

static func order_quad_corners(pts: PackedVector2Array) -> PackedVector2Array:
	var c := (pts[0] + pts[1] + pts[2] + pts[3]) * 0.25
	var arr: Array[Vector2] = [pts[0], pts[1], pts[2], pts[3]]
	arr.sort_custom(func(a: Vector2, b: Vector2): return atan2(a.y - c.y, a.x - c.x) < atan2(b.y - c.y, b.x - c.x))
	var tl_idx := 0
	var best_sum: float = arr[0].x + arr[0].y
	for i in range(1, 4):
		if arr[i].x + arr[i].y < best_sum:
			best_sum = arr[i].x + arr[i].y
			tl_idx = i
	var ordered := PackedVector2Array([arr[tl_idx], arr[(tl_idx + 1) & 3], arr[(tl_idx + 2) & 3], arr[(tl_idx + 3) & 3]])
	if cross_2d(ordered[0], ordered[1], ordered[2]) < 0.0:
		var tmp := ordered[1]
		ordered[1] = ordered[3]
		ordered[3] = tmp
	return ordered

static func fit_auto_perspective_quad(poly: PackedVector2Array) -> PackedVector2Array:
	if poly.size() == 4:
		return order_quad_corners(poly)
	var c := Vector2.ZERO
	for p in poly:
		c += p
	c /= float(poly.size())
	var sxx := 0.0
	var syy := 0.0
	var sxy := 0.0
	for p in poly:
		var d := p - c
		sxx += d.x * d.x
		syy += d.y * d.y
		sxy += d.x * d.y
	var theta := 0.5 * atan2(2.0 * sxy, sxx - syy)
	var cs := cos(theta)
	var sn := sin(theta)
	var min_sum := 1e30
	var max_sum := -1e30
	var min_diff := 1e30
	var max_diff := -1e30
	var tl := poly[0]
	var br := poly[0]
	var tr := poly[0]
	var bl := poly[0]
	for p in poly:
		var d := p - c
		var u := d.x * cs + d.y * sn
		var v := -d.x * sn + d.y * cs
		if u + v < min_sum:
			min_sum = u + v; tl = p
		if u + v > max_sum:
			max_sum = u + v; br = p
		if u - v > max_diff:
			max_diff = u - v; tr = p
		if u - v < min_diff:
			min_diff = u - v; bl = p
	return order_quad_corners(PackedVector2Array([tl, tr, br, bl]))

static func solve_homography(dst: PackedVector2Array, src: PackedVector2Array) -> Dictionary:
	var M: Array = []
	for r in 8:
		var row := PackedFloat64Array()
		row.resize(9)
		M.append(row)
	for i in 4:
		var u := dst[i].x
		var v := dst[i].y
		var x := src[i].x
		var y := src[i].y
		var r0 := i * 2
		var r1 := r0 + 1
		M[r0][0] = u; M[r0][1] = v; M[r0][2] = 1.0; M[r0][6] = -u * x; M[r0][7] = -v * x; M[r0][8] = x
		M[r1][3] = u; M[r1][4] = v; M[r1][5] = 1.0; M[r1][6] = -u * y; M[r1][7] = -v * y; M[r1][8] = y

	for col in 8:
		var pivot := col
		var max_val := absf(M[col][col])
		for row in range(col + 1, 8):
			if absf(M[row][col]) > max_val:
				max_val = absf(M[row][col])
				pivot = row
		if max_val < 1e-10:
			return {"ok": false, "H": []}
		if pivot != col:
			var tmp = M[col]
			M[col] = M[pivot]
			M[pivot] = tmp
		var diag: float = M[col][col]
		for k in range(col, 9):
			M[col][k] /= diag
		for row in 8:
			if row == col:
				continue
			var factor: float = M[row][col]
			if factor != 0.0:
				for k in range(col, 9):
					M[row][k] -= factor * M[col][k]

	var H: Array[float] = [0, 0, 0, 0, 0, 0, 0, 0, 1.0]
	for i in 8:
		H[i] = float(M[i][8])
	return {"ok": true, "H": H}
