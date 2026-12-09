extends Control

# ==============================================================================
# Enums, Constants & Embedded True-Resolution GPU Homography Shader
# ==============================================================================

enum RipMode { POLYGON, QUAD_UNWARP, CURVED_UNWARP }
enum AtlasToolMode { TRANSFORM, PERSPECTIVE }
enum DragMode {
	NONE, PAN_ATLAS, PAN_SOURCE, MOVE_PIECE, SCALE_CORNER,
	ROTATE_PIECE, WARP_CORNER, SOURCE_QUAD_CORNER, SOURCE_CURVE_MID
}

const MIN_POT := 16
const MAX_POT := 8192

# Snaps `wpos` to discrete atlas pixel centers (`floor(raw_wpos) + vec2(0.5)`)
# so the live viewport shows the exact pixelation/resolution of the final exported atlas!
const HOMOGRAPHY_SHADER_CODE := """
shader_type canvas_item;
uniform sampler2D piece_tex : filter_linear;
uniform vec2 bbox_min;
uniform vec2 bbox_size;
uniform vec3 inv_h0;
uniform vec3 inv_h1;
uniform vec3 inv_h2;
uniform bool flip_h;
uniform bool flip_v;
uniform bool use_nearest;

void fragment() {
	vec2 raw_wpos = bbox_min + UV * bbox_size;
	// Snap to the exact integer pixel grid of the output atlas:
	vec2 wpos = floor(raw_wpos) + vec2(0.5);
	float w = inv_h2.x * wpos.x + inv_h2.y * wpos.y + inv_h2.z;
	if (abs(w) < 1e-7) discard;
	float u = (inv_h0.x * wpos.x + inv_h0.y * wpos.y + inv_h0.z) / w;
	float v = (inv_h1.x * wpos.x + inv_h1.y * wpos.y + inv_h1.z) / w;
	if (u < 0.0 || u > 1.0 || v < 0.0 || v > 1.0) discard;
	if (flip_h) u = 1.0 - u;
	if (flip_v) v = 1.0 - v;
	vec2 ts = vec2(textureSize(piece_tex, 0));
	if (use_nearest) {
		COLOR = texelFetch(piece_tex, clamp(ivec2(floor(vec2(u, v) * ts)), ivec2(0), ivec2(ts) - ivec2(1)), 0);
	} else {
		// Exact bilinear sample at the snapped atlas texel center (no mipmap blur)
		COLOR = textureLod(piece_tex, vec2(u, v), 0.0);
	}
}
"""

# ==============================================================================
# Data Classes
# ==============================================================================

class SourceImage:
	var path: String
	var name: String
	var img: Image
	var tex: ImageTexture
	var ripped_polys: Array[PackedVector2Array] = []

class AtlasPiece:
	var id: int
	var label: String
	var img: Image
	var tex: ImageTexture
	var corners: PackedVector2Array # 4 corners: 0=TL, 1=TR, 2=BR, 3=BL
	var flip_h := false
	var flip_v := false
	var inv_h: Array[float] = [1,0,0, 0,1,0, 0,0,1]
	var valid_h := true
	var bbox: Rect2i

	func duplicate_piece() -> AtlasPiece:
		var p := AtlasPiece.new()
		p.id = id
		p.label = label
		p.img = img
		p.tex = tex
		p.corners = corners.duplicate()
		p.flip_h = flip_h
		p.flip_v = flip_v
		p.inv_h = inv_h.duplicate()
		p.valid_h = valid_h
		p.bbox = bbox
		return p

	func init_rect(x: float, y: float, w: float, h: float, solve_fn: Callable) -> void:
		corners = PackedVector2Array([
			Vector2(x, y), Vector2(x + w, y), Vector2(x + w, y + h), Vector2(x, y + h)
		])
		update_cache(solve_fn)

	func update_cache(solve_fn: Callable) -> void:
		var min_x := corners[0].x
		var max_x := corners[0].x
		var min_y := corners[0].y
		var max_y := corners[0].y
		for i in range(1, 4):
			min_x = minf(min_x, corners[i].x)
			max_x = maxf(max_x, corners[i].x)
			min_y = minf(min_y, corners[i].y)
			max_y = maxf(max_y, corners[i].y)
		var ix0 := int(floor(min_x))
		var iy0 := int(floor(min_y))
		var ix1 := int(ceil(max_x))
		var iy1 := int(ceil(max_y))
		bbox = Rect2i(ix0, iy0, maxi(1, ix1 - ix0), maxi(1, iy1 - iy0))

		var uv_quad := PackedVector2Array([Vector2(0,0), Vector2(1,0), Vector2(1,1), Vector2(0,1)])
		var res: Dictionary = solve_fn.call(corners, uv_quad)
		valid_h = res["ok"]
		if valid_h:
			inv_h = res["H"]

	func center() -> Vector2:
		return (corners[0] + corners[1] + corners[2] + corners[3]) * 0.25

	func translate(delta: Vector2, solve_fn: Callable) -> void:
		for i in 4:
			corners[i] += delta
		update_cache(solve_fn)

	func clamp_non_negative(solve_fn: Callable) -> void:
		var min_x := corners[0].x
		var min_y := corners[0].y
		for i in range(1, 4):
			min_x = minf(min_x, corners[i].x)
			min_y = minf(min_y, corners[i].y)
		var dx := -min_x if min_x < 0.0 else 0.0
		var dy := -min_y if min_y < 0.0 else 0.0
		if dx != 0.0 or dy != 0.0:
			translate(Vector2(dx, dy), solve_fn)
		else:
			update_cache(solve_fn)

	func rotate_around_center(radians: float, solve_fn: Callable) -> void:
		var c := center()
		for i in 4:
			corners[i] = c + (corners[i] - c).rotated(radians)
		clamp_non_negative(solve_fn)

	func auto_rectify(solve_fn: Callable) -> void:
		var c := center()
		var rw := maxf(2.0, round((corners[0].distance_to(corners[1]) + corners[3].distance_to(corners[2])) * 0.5))
		var rh := maxf(2.0, round((corners[0].distance_to(corners[3]) + corners[1].distance_to(corners[2])) * 0.5))
		init_rect(maxf(0.0, round(c.x - rw * 0.5)), maxf(0.0, round(c.y - rh * 0.5)), rw, rh, solve_fn)
		clamp_non_negative(solve_fn)

	func reset_transform(solve_fn: Callable) -> void:
		var c := center()
		flip_h = false
		flip_v = false
		init_rect(maxf(0.0, round(c.x - img.get_width() * 0.5)), maxf(0.0, round(c.y - img.get_height() * 0.5)), img.get_width(), img.get_height(), solve_fn)

# ==============================================================================
# Application State & Node References
# ==============================================================================

@onready var atlas_canvas: Control = $VBox/Split/LeftBox/AtlasCanvas
@onready var source_canvas: Control = $VBox/Split/RightBox/SourceCanvas
@onready var source_tabs: TabBar = $VBox/Split/RightBox/TabRow/SourceTabs
@onready var lbl_atlas_info: Label = $VBox/StatusBar/LblAtlasInfo
@onready var lbl_status: Label = $VBox/StatusBar/LblStatus
@onready var lbl_cursor: Label = $VBox/StatusBar/LblCursor

var homography_shader: Shader
var piece_layer: Node2D
var atlas_overlay: Control
var piece_quads: Array[ColorRect] = []

var sources: Array[SourceImage] = []
var active_source_idx := -1
var current_poly := PackedVector2Array()

# Curved Coons Patch State
var curve_edit_active := false
var curve_corners := PackedVector2Array([Vector2.ZERO, Vector2.ZERO, Vector2.ZERO, Vector2.ZERO])
var curve_mids := PackedVector2Array([Vector2.ZERO, Vector2.ZERO, Vector2.ZERO, Vector2.ZERO])

# Atlas State
var pieces: Array[AtlasPiece] = []
var next_piece_id := 1
var selected_piece_idx := -1
var tight_w := 0
var tight_h := 0
var atlas_w := 0
var atlas_h := 0
var undo_stack: Array = []
var redo_stack: Array = []

# Viewports (cam_x, cam_y, zoom)
var atlas_cam := Vector2(-32, -32)
var atlas_zoom := 1.0
var src_cam := Vector2.ZERO
var src_zoom := 1.0

# Tool Settings
var rip_mode := RipMode.POLYGON
var auto_persp_poly := false
var atlas_tool := AtlasToolMode.TRANSFORM
var use_nearest := false
var pixel_snap := true
var edge_magnet := false
var pot_sizing := true
var atlas_grid_snap := true
var atlas_padding := 2
var inset_px := 0.0

# Interaction State
var drag_mode := DragMode.NONE
var active_handle_idx := -1
var drag_start_screen := Vector2.ZERO
var drag_start_world := Vector2.ZERO
var drag_orig_cam := Vector2.ZERO
var drag_orig_piece: AtlasPiece
var drag_orig_curve_corners := PackedVector2Array()
var drag_orig_curve_mids := PackedVector2Array()
var space_held := false

# ==============================================================================
# Initialization & Signal Wiring
# ==============================================================================

func _ready() -> void:
	homography_shader = Shader.new()
	homography_shader.code = HOMOGRAPHY_SHADER_CODE

	piece_layer = Node2D.new()
	atlas_canvas.add_child(piece_layer)

	atlas_overlay = Control.new()
	atlas_overlay.set_anchors_preset(Control.PRESET_FULL_RECT)
	atlas_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	atlas_canvas.add_child(atlas_overlay)

	# Connect custom drawing & GUI input on both viewports
	atlas_canvas.draw.connect(_draw_atlas_backdrop)
	atlas_overlay.draw.connect(_draw_atlas_overlay)
	atlas_canvas.gui_input.connect(_on_atlas_gui_input)
	source_canvas.draw.connect(_draw_source_canvas)
	source_canvas.gui_input.connect(_on_source_gui_input)

	# Connect Top Toolbar
	$VBox/TopBar/BtnOpen.pressed.connect(func(): $OpenDialog.popup_centered())
	$VBox/TopBar/BtnExport.pressed.connect(func():
		$SaveDialog.current_file = "atlas.png"
		$SaveDialog.popup_centered()
	)
	$VBox/TopBar/BtnMode.pressed.connect(_cycle_rip_mode)
	$VBox/TopBar/BtnAutoPersp.toggled.connect(func(on: bool):
		auto_persp_poly = on
		_update_ui_buttons()
		_redraw_all()
	)
	$VBox/TopBar/BtnAutoCurve.pressed.connect(_trigger_auto_curve)
	$VBox/TopBar/BtnCommitCurve.pressed.connect(_commit_curved_patch)
	$VBox/TopBar/BtnPixSnap.toggled.connect(func(on: bool): pixel_snap = on)
	$VBox/TopBar/BtnMagnet.toggled.connect(func(on: bool): edge_magnet = on)
	$VBox/TopBar/BtnInset.pressed.connect(_cycle_inset)
	$VBox/TopBar/BtnFilter.pressed.connect(func():
		use_nearest = not use_nearest
		_update_ui_buttons()
		_redraw_all()
	)
	$VBox/TopBar/BtnPoT.toggled.connect(func(on: bool):
		pot_sizing = on
		_recompute_atlas_bounds()
		_update_ui_buttons()
		_redraw_all()
	)
	$VBox/TopBar/BtnPad.pressed.connect(_cycle_padding)
	$VBox/TopBar/BtnPack.pressed.connect(_auto_pack_atlas)
	$VBox/TopBar/BtnTrim.pressed.connect(_trim_origin)
	$VBox/TopBar/BtnHelp.pressed.connect(func(): $HelpDialog.popup_centered())

	# Connect Atlas Sub-bar
	$VBox/Split/LeftBox/AtlasBar/BtnToolTrans.pressed.connect(func():
		atlas_tool = AtlasToolMode.TRANSFORM
		_update_ui_buttons()
		_redraw_all()
	)
	$VBox/Split/LeftBox/AtlasBar/BtnToolPersp.pressed.connect(func():
		atlas_tool = AtlasToolMode.PERSPECTIVE
		_update_ui_buttons()
		_redraw_all()
	)
	$VBox/Split/LeftBox/AtlasBar/BtnAutoRect.pressed.connect(_auto_rect_selected_piece)
	$VBox/Split/LeftBox/AtlasBar/BtnRot90.pressed.connect(func(): _rotate_selected_90(false))
	$VBox/Split/LeftBox/AtlasBar/BtnFlipH.pressed.connect(func():
		if selected_piece_idx >= 0:
			_push_undo()
			pieces[selected_piece_idx].flip_h = not pieces[selected_piece_idx].flip_h
			_redraw_all()
	)
	$VBox/Split/LeftBox/AtlasBar/BtnFlipV.pressed.connect(func():
		if selected_piece_idx >= 0:
			_push_undo()
			pieces[selected_piece_idx].flip_v = not pieces[selected_piece_idx].flip_v
			_redraw_all()
	)
	$VBox/Split/LeftBox/AtlasBar/BtnReset.pressed.connect(func():
		if selected_piece_idx >= 0:
			_push_undo()
			pieces[selected_piece_idx].reset_transform(_solve_homography)
			_recompute_atlas_bounds()
			_redraw_all()
	)
	$VBox/Split/LeftBox/AtlasBar/BtnDelete.pressed.connect(_delete_selected_piece)

	# Connect Tabs & File Dialogs
	$VBox/Split/RightBox/TabRow/BtnAddTab.pressed.connect(func(): $OpenDialog.popup_centered())
	source_tabs.tab_changed.connect(_on_tab_changed)
	source_tabs.tab_close_pressed.connect(_on_tab_closed)
	$OpenDialog.files_selected.connect(func(paths: PackedStringArray):
		for p in paths:
			_import_source_image(p)
	)
	$SaveDialog.file_selected.connect(_export_atlas_png)
	_update_ui_buttons()

func _redraw_all() -> void:
	_sync_piece_nodes()
	atlas_canvas.queue_redraw()
	atlas_overlay.queue_redraw()
	source_canvas.queue_redraw()

func _set_status(msg: String) -> void:
	lbl_status.text = msg

# ==============================================================================
# Math, Homography, Coons Patch & Image Extraction
# ==============================================================================

func _next_pow2(v: int) -> int:
	if v <= MIN_POT:
		return MIN_POT
	var p := 1
	while p < v and p < MAX_POT:
		p <<= 1
	return p

func _cross_2d(o: Vector2, a: Vector2, b: Vector2) -> float:
	return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)

func _is_convex_quad(q: PackedVector2Array) -> bool:
	var s := 0.0
	for i in 4:
		var c := _cross_2d(q[i], q[(i + 1) & 3], q[(i + 2) & 3])
		if absf(c) < 1.0:
			return false
		if s == 0.0:
			s = c
		elif (c > 0.0) != (s > 0.0):
			return false
	return true

func _eval_quad_bezier_mid(a: Vector2, mid: Vector2, b: Vector2, t: float) -> Vector2:
	var ctrl := 2.0 * mid - 0.5 * (a + b)
	var omt := 1.0 - t
	return (omt * omt) * a + (2.0 * omt * t) * ctrl + (t * t) * b

func _quad_arc_length(a: Vector2, mid: Vector2, b: Vector2, steps := 28) -> float:
	var length := 0.0
	var prev := a
	for i in range(1, steps + 1):
		var cur := _eval_quad_bezier_mid(a, mid, b, float(i) / float(steps))
		length += prev.distance_to(cur)
		prev = cur
	return length

func _eval_coons_patch(corners: PackedVector2Array, mids: PackedVector2Array, u: float, v: float) -> Vector2:
	var top_p := _eval_quad_bezier_mid(corners[0], mids[0], corners[1], u)
	var bot_p := _eval_quad_bezier_mid(corners[3], mids[2], corners[2], u)
	var left_p := _eval_quad_bezier_mid(corners[0], mids[3], corners[3], v)
	var right_p := _eval_quad_bezier_mid(corners[1], mids[1], corners[2], v)
	var omu := 1.0 - u
	var omv := 1.0 - v
	var b := omu * omv * corners[0] + u * omv * corners[1] + u * v * corners[2] + omu * v * corners[3]
	return omv * top_p + v * bot_p + omu * left_p + u * right_p - b

func _order_quad_corners(pts: PackedVector2Array) -> PackedVector2Array:
	var c := (pts[0] + pts[1] + pts[2] + pts[3]) * 0.25
	var arr: Array[Vector2] = [pts[0], pts[1], pts[2], pts[3]]
	arr.sort_custom(func(a: Vector2, b: Vector2): return atan2(a.y - c.y, a.x - c.x) < atan2(b.y - c.y, b.x - c.x))
	var tl_idx := 0
	var best_sum: float = arr[0].x + arr[0].y
	for i in range(1, 4):
		if arr[i].x + arr[i].y < best_sum:
			best_sum = arr[i].x + arr[i].y
			tl_idx = i
	var ordered := PackedVector2Array([arr[tl_idx], arr[(tl_idx+1)&3], arr[(tl_idx+2)&3], arr[(tl_idx+3)&3]])
	if _cross_2d(ordered[0], ordered[1], ordered[2]) < 0.0:
		var tmp := ordered[1]
		ordered[1] = ordered[3]
		ordered[3] = tmp
	return ordered

func _fit_auto_perspective_quad(poly: PackedVector2Array) -> PackedVector2Array:
	if poly.size() == 4:
		return _order_quad_corners(poly)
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
			min_sum = u + v
			tl = p
		if u + v > max_sum:
			max_sum = u + v
			br = p
		if u - v > max_diff:
			max_diff = u - v
			tr = p
		if u - v < min_diff:
			min_diff = u - v
			bl = p
	return _order_quad_corners(PackedVector2Array([tl, tr, br, bl]))

func _solve_homography(dst: PackedVector2Array, src: PackedVector2Array) -> Dictionary:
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
		M[r0][0] = u; M[r0][1] = v; M[r0][2] = 1.0; M[r0][6] = -u*x; M[r0][7] = -v*x; M[r0][8] = x
		M[r1][3] = u; M[r1][4] = v; M[r1][5] = 1.0; M[r1][6] = -u*y; M[r1][7] = -v*y; M[r1][8] = y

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

	var H: Array[float] = [0,0,0, 0,0,0, 0,0,1.0]
	for i in 8:
		H[i] = float(M[i][8])
	return {"ok": true, "H": H}

func _sobel_grad(bytes: PackedByteArray, w: int, h: int, x: int, y: int) -> float:
	if x <= 0 or x >= w - 1 or y <= 0 or y >= h - 1:
		return 0.0
	var luma := func(px: int, py: int) -> float:
		var idx := (py * w + px) * 4
		return 0.299 * bytes[idx] + 0.587 * bytes[idx+1] + 0.114 * bytes[idx+2]
	var gx: float = -luma.call(x-1, y-1) + luma.call(x+1, y-1) - 2.0*luma.call(x-1, y) + 2.0*luma.call(x+1, y) - luma.call(x-1, y+1) + luma.call(x+1, y+1)
	var gy: float = -luma.call(x-1, y-1) - 2.0*luma.call(x, y-1) - luma.call(x+1, y-1) + luma.call(x-1, y+1) + 2.0*luma.call(x, y+1) + luma.call(x+1, y+1)
	return sqrt(gx * gx + gy * gy) * 0.25

func _sample_bytes(bytes: PackedByteArray, w: int, h: int, sx: float, sy: float, out_buf: PackedByteArray, out_idx: int) -> void:
	if use_nearest:
		var ix := clampi(int(floor(sx)), 0, w - 1)
		var iy := clampi(int(floor(sy)), 0, h - 1)
		var si := (iy * w + ix) * 4
		out_buf[out_idx] = bytes[si]
		out_buf[out_idx+1] = bytes[si+1]
		out_buf[out_idx+2] = bytes[si+2]
		out_buf[out_idx+3] = bytes[si+3]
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
		var val := bytes[i00+c]*w00 + bytes[i10+c]*w10 + bytes[i01+c]*w01 + bytes[i11+c]*w11
		out_buf[out_idx+c] = clampi(int(round(val)), 0, 255)

func _extract_polygon_image(src: Image, poly: PackedVector2Array) -> Image:
	var min_v := poly[0]
	var max_v := poly[0]
	for p in poly:
		min_v.x = minf(min_v.x, p.x)
		min_v.y = minf(min_v.y, p.y)
		max_v.x = maxf(max_v.x, p.x)
		max_v.y = maxf(max_v.y, p.y)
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
	var t_min_x := rw
	var t_min_y := rh
	var t_max_x := -1
	var t_max_y := -1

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
					var cp := Geometry2D.get_closest_point_to_segment(pt, poly[i], poly[(i+1)%poly.size()])
					min_d = minf(min_d, pt.distance_to(cp))
				if min_d < inset_px:
					continue
			var si := ((y0 + py) * w + (x0 + px)) * 4
			if src_b[si + 3] == 0:
				continue
			var di := (py * rw + px) * 4
			dst_b[di] = src_b[si]
			dst_b[di+1] = src_b[si+1]
			dst_b[di+2] = src_b[si+2]
			dst_b[di+3] = src_b[si+3]
			t_min_x = mini(t_min_x, px)
			t_max_x = maxi(t_max_x, px)
			t_min_y = mini(t_min_y, py)
			t_max_y = maxi(t_max_y, py)

	if t_max_x < t_min_x:
		return null
	var full_img := Image.create_from_data(rw, rh, false, Image.FORMAT_RGBA8, dst_b)
	return full_img.get_region(Rect2i(t_min_x, t_min_y, t_max_x - t_min_x + 1, t_max_y - t_min_y + 1))

func _extract_quad_unwarp_image(src: Image, quad: PackedVector2Array) -> Image:
	var sp := _order_quad_corners(quad)
	var out_w := clampi(int(round(maxf(sp[0].distance_to(sp[1]), sp[3].distance_to(sp[2])))), 4, 4096)
	var out_h := clampi(int(round(maxf(sp[0].distance_to(sp[3]), sp[1].distance_to(sp[2])))), 4, 4096)
	var mx := minf(inset_px, out_w * 0.25)
	var my := minf(inset_px, out_h * 0.25)
	var fw := maxi(2, int(round(out_w - 2.0 * mx)))
	var fh := maxi(2, int(round(out_h - 2.0 * my)))

	var dp := PackedVector2Array([Vector2(0,0), Vector2(out_w,0), Vector2(out_w,out_h), Vector2(0,out_h)])
	var res := _solve_homography(dp, sp)
	if not res["ok"]:
		return _extract_polygon_image(src, quad)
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
			_sample_bytes(src_b, w, h, sx, sy, out_b, (y * fw + x) * 4)

	return Image.create_from_data(fw, fh, false, Image.FORMAT_RGBA8, out_b)

func _extract_curved_coons_image(src: Image, corners: PackedVector2Array, mids: PackedVector2Array) -> Image:
	var top_arc := _quad_arc_length(corners[0], mids[0], corners[1])
	var bot_arc := _quad_arc_length(corners[3], mids[2], corners[2])
	var left_arc := _quad_arc_length(corners[0], mids[3], corners[3])
	var right_arc := _quad_arc_length(corners[1], mids[1], corners[2])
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
			var sp := _eval_coons_patch(corners, mids, u, v)
			_sample_bytes(src_b, w, h, sp.x, sp.y, out_b, (y * fw + x) * 4)

	return Image.create_from_data(fw, fh, false, Image.FORMAT_RGBA8, out_b)

func _trigger_auto_curve() -> void:
	if not curve_edit_active or active_source_idx < 0:
		return
	var img := sources[active_source_idx].img
	var bytes := img.get_data()
	var w := img.get_width()
	var h := img.get_height()
	for e in 4:
		var a := curve_corners[e]
		var b := curve_corners[(e + 1) & 3]
		var chord_mid := a.lerp(b, 0.5)
		var v := b - a
		var length := v.length()
		if length < 12.0:
			curve_mids[e] = chord_mid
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
				var pt := _eval_quad_bezier_mid(a, cand, b, float(s) / 14.0)
				var ix := int(round(pt.x))
				var iy := int(round(pt.y))
				if ix > 1 and ix < w - 2 and iy > 1 and iy < h - 2:
					sum_g += _sobel_grad(bytes, w, h, ix, iy)
					valid += 1
			if valid > 0:
				var score := (sum_g / valid) / (1.0 + absf(off) * 0.004)
				if score > best_score:
					best_score = score
					best_off = off
		curve_mids[e] = Vector2(clampf(chord_mid.x + norm.x * best_off, 0, w), clampf(chord_mid.y + norm.y * best_off, 0, h))
	_set_status("Auto-fitted curve handles to arch contour. Press Enter to rip.")
	_redraw_all()

# ==============================================================================
# Workflow Actions (Import, Rip, Pack, Undo/Redo, Export)
# ==============================================================================

func _import_source_image(path: String) -> void:
	var img := Image.load_from_file(path)
	if img == null or img.is_empty():
		_set_status("Failed to load image: " + path.get_file())
		return
	img.convert(Image.FORMAT_RGBA8)
	var s := SourceImage.new()
	s.path = path
	s.name = path.get_file()
	s.img = img
	s.tex = ImageTexture.create_from_image(img)
	sources.append(s)
	source_tabs.add_tab(s.name)
	active_source_idx = sources.size() - 1
	source_tabs.current_tab = active_source_idx
	current_poly.clear()
	curve_edit_active = false
	_fit_viewport(img.get_width(), img.get_height(), source_canvas.size, false)
	_update_ui_buttons()
	_redraw_all()
	_set_status("Loaded %s (%dx%d)" % [s.name, img.get_width(), img.get_height()])

func _begin_curved_edit(ordered_corners: PackedVector2Array) -> void:
	curve_corners = ordered_corners.duplicate()
	curve_mids.resize(4)
	for e in 4:
		curve_mids[e] = curve_corners[e].lerp(curve_corners[(e + 1) & 3], 0.5)
	curve_edit_active = true
	current_poly.clear()
	_update_ui_buttons()
	_redraw_all()
	_set_status("Curved Mode: Drag yellow handles to match arch (Shift=symmetric, C=Auto-Curve, Enter=Rip).")

func _commit_curved_patch() -> void:
	if not curve_edit_active or active_source_idx < 0:
		return
	var ripped := _extract_curved_coons_image(sources[active_source_idx].img, curve_corners, curve_mids)
	var ghost := PackedVector2Array()
	for e in 4:
		for s in 10:
			ghost.append(_eval_quad_bezier_mid(curve_corners[e], curve_mids[e], curve_corners[(e+1)&3], float(s)/10.0))
	curve_edit_active = false
	_add_ripped_to_atlas(ripped, "curved perspective patch", ghost)

func _commit_current_polygon(force_auto_persp := false) -> void:
	if active_source_idx < 0 or current_poly.size() < 3:
		return
	var src_img := sources[active_source_idx].img
	var ripped: Image
	var desc := "polygon"
	if rip_mode == RipMode.QUAD_UNWARP and current_poly.size() == 4:
		ripped = _extract_quad_unwarp_image(src_img, current_poly)
		desc = "unwarped quad"
	elif (force_auto_persp or auto_persp_poly) and current_poly.size() >= 4:
		ripped = _extract_quad_unwarp_image(src_img, _fit_auto_perspective_quad(current_poly))
		desc = "auto-rectified quad"
	else:
		ripped = _extract_polygon_image(src_img, current_poly)
	var ghost := current_poly.duplicate()
	current_poly.clear()
	_add_ripped_to_atlas(ripped, desc, ghost)

func _add_ripped_to_atlas(ripped: Image, desc: String, ghost: PackedVector2Array) -> void:
	if ripped == null or ripped.is_empty() or ripped.get_width() < 1 or ripped.get_height() < 1:
		_set_status("Selection produced empty texture (try a larger selection).")
		_update_ui_buttons()
		_redraw_all()
		return
	if active_source_idx >= 0 and ghost.size() >= 3:
		sources[active_source_idx].ripped_polys.append(ghost)
	_push_undo()

	var px := atlas_padding
	var py := atlas_padding
	if pieces.size() > 0:
		var last := pieces[pieces.size() - 1]
		var try_x := last.bbox.end.x + atlas_padding
		var target_w := maxi(atlas_w, _next_pow2(ripped.get_width() + atlas_padding * 2))
		if try_x + ripped.get_width() <= target_w:
			px = try_x
			py = last.bbox.position.y
		else:
			px = atlas_padding
			py = tight_h + atlas_padding

	var was_empty := pieces.is_empty()
	var np := AtlasPiece.new()
	np.id = next_piece_id
	next_piece_id += 1
	np.label = "piece_%d" % np.id
	np.img = ripped
	np.tex = ImageTexture.create_from_image(ripped)
	np.init_rect(px, py, ripped.get_width(), ripped.get_height(), _solve_homography)
	pieces.append(np)
	selected_piece_idx = pieces.size() - 1
	_recompute_atlas_bounds()
	if was_empty:
		_fit_viewport(atlas_w, atlas_h, atlas_canvas.size, true)
	_update_ui_buttons()
	_redraw_all()
	_set_status("Ripped %s (%dx%d) -> Atlas %dx%d" % [desc, ripped.get_width(), ripped.get_height(), atlas_w, atlas_h])

func _recompute_atlas_bounds() -> void:
	if pieces.is_empty():
		tight_w = 0
		tight_h = 0
		atlas_w = 0
		atlas_h = 0
		lbl_atlas_info.text = "Atlas: Empty"
		return
	var mr := 0
	var mb := 0
	for p in pieces:
		p.clamp_non_negative(_solve_homography)
		mr = maxi(mr, p.bbox.end.x)
		mb = maxi(mb, p.bbox.end.y)
	tight_w = mr
	tight_h = mb
	atlas_w = _next_pow2(tight_w) if pot_sizing else maxi(1, tight_w)
	atlas_h = _next_pow2(tight_h) if pot_sizing else maxi(1, tight_h)
	lbl_atlas_info.text = "Atlas: %dx%d (Tight: %dx%d | %d pcs)" % [atlas_w, atlas_h, tight_w, tight_h, pieces.size()]

func _export_atlas_png(out_path: String) -> void:
	_recompute_atlas_bounds()
	if atlas_w <= 0 or atlas_h <= 0:
		return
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
		var H := p.inv_h
		var sample_buf := PackedByteArray()
		sample_buf.resize(4)

		for y in range(y0, y1):
			var wy := y + 0.5
			for x in range(x0, x1):
				var wx := x + 0.5
				var w := H[6] * wx + H[7] * wy + H[8]
				if absf(w) < 1e-9:
					continue
				var u := (H[0] * wx + H[1] * wy + H[2]) / w
				var v := (H[3] * wx + H[4] * wy + H[5]) / w
				if u < 0.0 or u > 1.0 or v < 0.0 or v > 1.0:
					continue
				if p.flip_h:
					u = 1.0 - u
				if p.flip_v:
					v = 1.0 - v
				_sample_bytes(p_bytes, pw, ph, u * pw, v * ph, sample_buf, 0)
				if sample_buf[3] == 0:
					continue
				var di := (y * atlas_w + x) * 4
				if sample_buf[3] == 255 or out_b[di+3] == 0:
					for c in 4:
						out_b[di+c] = sample_buf[c]
				else:
					var sa := sample_buf[3] / 255.0
					var da := out_b[di+3] / 255.0
					var oa := sa + da * (1.0 - sa)
					for c in 3:
						out_b[di+c] = clampi(int(round((sample_buf[c]*sa + out_b[di+c]*da*(1.0 - sa)) / oa)), 0, 255)
					out_b[di+3] = clampi(int(round(oa * 255.0)), 0, 255)

	var out_img := Image.create_from_data(atlas_w, atlas_h, false, Image.FORMAT_RGBA8, out_b)
	out_img.save_png(out_path)
	_set_status("Exported PNG: %s (%dx%d RGBA)" % [out_path.get_file(), atlas_w, atlas_h])

# ==============================================================================
# Custom Viewport Rendering (Atlas & Source)
# ==============================================================================

func _atlas_world_to_screen(wpos: Vector2) -> Vector2:
	return (wpos - atlas_cam) * atlas_zoom

func _atlas_screen_to_world(spos: Vector2) -> Vector2:
	return atlas_cam + spos / atlas_zoom

func _src_world_to_screen(wpos: Vector2) -> Vector2:
	return (wpos - src_cam) * src_zoom

func _src_screen_to_world(spos: Vector2) -> Vector2:
	return src_cam + spos / src_zoom

func _fit_viewport(world_w: float, world_h: float, pane_size: Vector2, is_atlas: bool) -> void:
	if world_w <= 0 or world_h <= 0 or pane_size.x <= 40:
		return
	var z := clampf(minf((pane_size.x - 64.0) / world_w, (pane_size.y - 64.0) / world_h), 0.1, 16.0)
	var cam := Vector2((world_w - pane_size.x / z) * 0.5, (world_h - pane_size.y / z) * 0.5)
	if is_atlas:
		atlas_zoom = z
		atlas_cam = cam
	else:
		src_zoom = z
		src_cam = cam

func _sync_piece_nodes() -> void:
	while piece_quads.size() > pieces.size():
		var old_rect: ColorRect = piece_quads.pop_back()
		old_rect.queue_free()

	while piece_quads.size() < pieces.size():
		var rect := ColorRect.new()
		rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
		var mat := ShaderMaterial.new()
		mat.shader = homography_shader
		rect.material = mat
		piece_layer.add_child(rect)
		piece_quads.append(rect)

	for i in pieces.size():
		var p := pieces[i]
		var rect := piece_quads[i]
		var ptl := _atlas_world_to_screen(Vector2(p.bbox.position))
		var pbr := _atlas_world_to_screen(Vector2(p.bbox.end))
		rect.position = ptl
		rect.size = pbr - ptl
		var mat: ShaderMaterial = rect.material
		mat.set_shader_parameter("piece_tex", p.tex)
		mat.set_shader_parameter("bbox_min", Vector2(p.bbox.position))
		mat.set_shader_parameter("bbox_size", Vector2(p.bbox.size))
		mat.set_shader_parameter("inv_h0", Vector3(p.inv_h[0], p.inv_h[1], p.inv_h[2]))
		mat.set_shader_parameter("inv_h1", Vector3(p.inv_h[3], p.inv_h[4], p.inv_h[5]))
		mat.set_shader_parameter("inv_h2", Vector3(p.inv_h[6], p.inv_h[7], p.inv_h[8]))
		mat.set_shader_parameter("flip_h", p.flip_h)
		mat.set_shader_parameter("flip_v", p.flip_v)
		mat.set_shader_parameter("use_nearest", use_nearest)

func _draw_atlas_backdrop() -> void:
	atlas_canvas.draw_rect(Rect2(Vector2.ZERO, atlas_canvas.size), Color(0.32, 0.32, 0.34))
	if atlas_w <= 0 or atlas_h <= 0:
		atlas_canvas.draw_string(ThemeDB.fallback_font, Vector2(24, 36), "Texture Atlas (Empty) — Rip a region from a source image on the right.", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, Color(0.85, 0.85, 0.85))
		return

	var tl := _atlas_world_to_screen(Vector2.ZERO)
	var br := _atlas_world_to_screen(Vector2(atlas_w, atlas_h))
	atlas_canvas.draw_rect(Rect2(tl, br - tl), Color(0.75, 0.75, 0.75))

func _draw_atlas_overlay() -> void:
	if atlas_w <= 0 or atlas_h <= 0:
		return

	var tl := _atlas_world_to_screen(Vector2.ZERO)
	var br := _atlas_world_to_screen(Vector2(atlas_w, atlas_h))

	# Subtle outlines for unselected pieces
	for i in pieces.size():
		if i == selected_piece_idx:
			continue
		var p := pieces[i]
		for e in 4:
			var a := _atlas_world_to_screen(p.corners[e])
			var b := _atlas_world_to_screen(p.corners[(e + 1) & 3])
			atlas_overlay.draw_line(a, b, Color(0.35, 0.35, 0.35, 0.5), 1.0)

	if tight_w != atlas_w or tight_h != atlas_h:
		var tbr := _atlas_world_to_screen(Vector2(tight_w, tight_h))
		atlas_overlay.draw_rect(Rect2(tl, tbr - tl), Color(1.0, 0.88, 0.25, 0.8), false, 1.0)
	atlas_overlay.draw_rect(Rect2(tl, br - tl), Color(0.2, 0.2, 0.2), false, 1.5)

	# Selected Piece Gizmo
	if selected_piece_idx >= 0 and selected_piece_idx < pieces.size():
		var p := pieces[selected_piece_idx]
		var is_persp := (atlas_tool == AtlasToolMode.PERSPECTIVE)
		var col := Color(0.95, 0.45, 0.05) if is_persp else Color(0.1, 0.55, 1.0)
		var sc := PackedVector2Array()
		for k in 4:
			sc.append(_atlas_world_to_screen(p.corners[k]))
		for e in 4:
			atlas_overlay.draw_line(sc[e], sc[(e + 1) & 3], col, 2.0)

		if not is_persp:
			var handles := _get_rotation_handle_screen(p)
			atlas_overlay.draw_line(handles[0], handles[1], col, 1.5)
			atlas_overlay.draw_circle(handles[1], 6.0, Color.WHITE)
			atlas_overlay.draw_arc(handles[1], 6.0, 0, TAU, 16, col, 2.0)

		for k in 4:
			if is_persp:
				atlas_overlay.draw_circle(sc[k], 6.0, Color.WHITE)
				atlas_overlay.draw_arc(sc[k], 6.0, 0, TAU, 16, col, 2.0)
			else:
				atlas_overlay.draw_rect(Rect2(sc[k] - Vector2(5, 5), Vector2(10, 10)), Color.WHITE)
				atlas_overlay.draw_rect(Rect2(sc[k] - Vector2(5, 5), Vector2(10, 10)), col, false, 1.5)

func _draw_source_canvas() -> void:
	source_canvas.draw_rect(Rect2(Vector2.ZERO, source_canvas.size), Color(0.32, 0.32, 0.34))
	if active_source_idx < 0 or active_source_idx >= sources.size():
		source_canvas.draw_string(ThemeDB.fallback_font, Vector2(24, 36), "Source Images (None loaded) — Click 'Open...' or press Ctrl+O.", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, Color(0.85, 0.85, 0.85))
		return

	source_canvas.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST if (use_nearest or src_zoom >= 2.0) else CanvasItem.TEXTURE_FILTER_LINEAR
	var s := sources[active_source_idx]
	var tl := _src_world_to_screen(Vector2.ZERO)
	var br := _src_world_to_screen(Vector2(s.img.get_width(), s.img.get_height()))
	source_canvas.draw_texture_rect(s.tex, Rect2(tl, br - tl), false)
	source_canvas.draw_rect(Rect2(tl, br - tl), Color(0.2, 0.2, 0.2), false, 1.0)

	# Ripped ghost outlines
	for poly in s.ripped_polys:
		for i in poly.size():
			source_canvas.draw_line(_src_world_to_screen(poly[i]), _src_world_to_screen(poly[(i+1)%poly.size()]), Color(0.1, 0.8, 0.2, 0.65), 1.5)

	# Curved Coons Patch Gizmo
	if curve_edit_active:
		var sub_col := Color(0.2, 0.75, 0.95, 0.65)
		for iv in range(1, 3):
			var v := float(iv) / 3.0
			var prev := _src_world_to_screen(_eval_coons_patch(curve_corners, curve_mids, 0.0, v))
			for step in range(1, 29):
				var cur := _src_world_to_screen(_eval_coons_patch(curve_corners, curve_mids, float(step)/28.0, v))
				source_canvas.draw_line(prev, cur, sub_col, 1.0)
				prev = cur
		for iu in range(1, 6):
			var u := float(iu) / 6.0
			var prev := _src_world_to_screen(_eval_coons_patch(curve_corners, curve_mids, u, 0.0))
			for step in range(1, 29):
				var cur := _src_world_to_screen(_eval_coons_patch(curve_corners, curve_mids, u, float(step)/28.0))
				source_canvas.draw_line(prev, cur, sub_col, 1.0)
				prev = cur
		for e in 4:
			var prev := _src_world_to_screen(curve_corners[e])
			for step in range(1, 29):
				var cur := _src_world_to_screen(_eval_quad_bezier_mid(curve_corners[e], curve_mids[e], curve_corners[(e+1)&3], float(step)/28.0))
				source_canvas.draw_line(prev, cur, Color(0.22, 0.78, 0.98), 2.5)
				prev = cur
		for c in 4:
			var cp := _src_world_to_screen(curve_corners[c])
			source_canvas.draw_rect(Rect2(cp - Vector2(5, 5), Vector2(10, 10)), Color.WHITE)
			source_canvas.draw_rect(Rect2(cp - Vector2(5, 5), Vector2(10, 10)), Color(0.0, 0.35, 0.85), false, 1.5)
		for m in 4:
			var mp := _src_world_to_screen(curve_mids[m])
			source_canvas.draw_circle(mp, 6.5, Color(1.0, 0.95, 0.0))
			source_canvas.draw_arc(mp, 6.5, 0, TAU, 16, Color.BLACK, 1.5)

	# Active Polygon in progress
	var m_pos := source_canvas.get_local_mouse_position()
	var snap_w := _compute_snapped_source_point(m_pos)
	var snap_s := _src_world_to_screen(snap_w)

	if current_poly.size() > 0:
		for i in range(current_poly.size() - 1):
			source_canvas.draw_line(_src_world_to_screen(current_poly[i]), _src_world_to_screen(current_poly[i+1]), Color(0.1, 0.55, 1.0), 2.0)
		source_canvas.draw_line(_src_world_to_screen(current_poly[current_poly.size()-1]), snap_s, Color(0.95, 0.45, 0.05), 1.5)
		if (rip_mode == RipMode.QUAD_UNWARP or rip_mode == RipMode.CURVED_UNWARP) and current_poly.size() == 3:
			source_canvas.draw_line(snap_s, _src_world_to_screen(current_poly[0]), Color(0.1, 0.85, 0.2), 1.5)
		if rip_mode == RipMode.POLYGON and auto_persp_poly and current_poly.size() >= 4:
			var pq := _fit_auto_perspective_quad(current_poly)
			for e in 4:
				source_canvas.draw_line(_src_world_to_screen(pq[e]), _src_world_to_screen(pq[(e+1)&3]), Color(1.0, 0.88, 0.25), 1.5)
		for i in current_poly.size():
			var vp := _src_world_to_screen(current_poly[i])
			source_canvas.draw_rect(Rect2(vp - Vector2(4, 4), Vector2(8, 8)), Color.GREEN if i == 0 else Color.WHITE)

# ==============================================================================
# Mouse & Keyboard Input Handling
# ==============================================================================

func _compute_snapped_source_point(spos: Vector2) -> Vector2:
	var w := _src_screen_to_world(spos)
	if active_source_idx < 0:
		return w
	var img := sources[active_source_idx].img
	w.x = clampf(w.x, 0.0, img.get_width())
	w.y = clampf(w.y, 0.0, img.get_height())
	if edge_magnet:
		var bytes := img.get_data()
		var iw := img.get_width()
		var ih := img.get_height()
		var ix := clampi(int(round(w.x)), 1, iw - 2)
		var iy := clampi(int(round(w.y)), 1, ih - 2)
		var best := 36.0
		var bx := ix
		var by := iy
		var snapped := false
		for y in range(maxi(1, iy - 6), mini(ih - 2, iy + 6) + 1):
			for x in range(maxi(1, ix - 6), mini(iw - 2, ix + 6) + 1):
				var g := _sobel_grad(bytes, iw, ih, x, y) / (1.0 + 0.18 * Vector2(x - ix, y - iy).length())
				if g > best:
					best = g
					bx = x
					by = y
					snapped = true
		if snapped:
			return Vector2(bx, by)
	if pixel_snap:
		w = w.round()
	return w

func _get_rotation_handle_screen(p: AtlasPiece) -> Array[Vector2]:
	var top_mid := (p.corners[0] + p.corners[1]) * 0.5
	var edge := p.corners[1] - p.corners[0]
	var norm := Vector2(edge.y, -edge.x).normalized() if edge.length() > 1e-5 else Vector2(0, -1)
	if norm.dot(top_mid - p.center()) < 0.0:
		norm = -norm
	var base := _atlas_world_to_screen(top_mid)
	return [base, base + norm * 24.0]

func _on_atlas_gui_input(ev: InputEvent) -> void:
	if ev is InputEventMouseButton:
		var mb := ev as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP or mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			if mb.pressed:
				var factor := 1.15 if mb.button_index == MOUSE_BUTTON_WHEEL_UP else (1.0 / 1.15)
				var before := _atlas_screen_to_world(mb.position)
				atlas_zoom = clampf(atlas_zoom * factor, 0.1, 32.0)
				atlas_cam = before - mb.position / atlas_zoom
				_redraw_all()
			return
		if mb.button_index == MOUSE_BUTTON_MIDDLE or (mb.button_index == MOUSE_BUTTON_LEFT and space_held):
			if mb.pressed:
				drag_mode = DragMode.PAN_ATLAS
				drag_start_screen = mb.position
				drag_orig_cam = atlas_cam
			else:
				drag_mode = DragMode.NONE
			return
		if mb.button_index == MOUSE_BUTTON_LEFT:
			if not mb.pressed:
				if drag_mode != DragMode.NONE:
					drag_mode = DragMode.NONE
					_recompute_atlas_bounds()
					_redraw_all()
				return
			# Check Selected Piece Handles
			if selected_piece_idx >= 0 and selected_piece_idx < pieces.size():
				var p := pieces[selected_piece_idx]
				if atlas_tool == AtlasToolMode.TRANSFORM:
					var rh := _get_rotation_handle_screen(p)[1]
					if mb.position.distance_to(rh) <= 10.0:
						_push_undo()
						drag_mode = DragMode.ROTATE_PIECE
						drag_start_world = _atlas_screen_to_world(mb.position)
						drag_orig_piece = p.duplicate_piece()
						return
				for k in 4:
					if mb.position.distance_to(_atlas_world_to_screen(p.corners[k])) <= 10.0:
						_push_undo()
						active_handle_idx = k
						drag_mode = DragMode.WARP_CORNER if (atlas_tool == AtlasToolMode.PERSPECTIVE or mb.ctrl_pressed) else DragMode.SCALE_CORNER
						drag_start_world = _atlas_screen_to_world(mb.position)
						drag_orig_piece = p.duplicate_piece()
						return
			# Hit-test Piece Body
			var wpos := _atlas_screen_to_world(mb.position)
			var hit := -1
			for i in range(pieces.size() - 1, -1, -1):
				if Geometry2D.is_point_in_polygon(wpos, pieces[i].corners):
					hit = i
					break
			selected_piece_idx = hit
			_update_ui_buttons()
			if hit >= 0:
				_push_undo()
				drag_mode = DragMode.MOVE_PIECE
				drag_start_screen = mb.position
				drag_orig_piece = pieces[hit].duplicate_piece()
			_redraw_all()

	elif ev is InputEventMouseMotion:
		var mm := ev as InputEventMouseMotion
		var w := _atlas_screen_to_world(mm.position)
		lbl_cursor.text = "Atlas (%d, %d)  %d%%" % [int(floor(w.x)), int(floor(w.y)), int(round(atlas_zoom * 100.0))]
		if drag_mode == DragMode.PAN_ATLAS:
			atlas_cam = drag_orig_cam - (mm.position - drag_start_screen) / atlas_zoom
			_redraw_all()
		elif drag_mode == DragMode.MOVE_PIECE and selected_piece_idx >= 0:
			var delta: Vector2 = ((mm.position - drag_start_screen) / atlas_zoom).round()
			var p := drag_orig_piece.duplicate_piece()
			p.translate(delta, _solve_homography)
			p.clamp_non_negative(_solve_homography)
			pieces[selected_piece_idx] = p
			_recompute_atlas_bounds()
			_redraw_all()
		elif drag_mode == DragMode.ROTATE_PIECE and selected_piece_idx >= 0:
			var c := drag_orig_piece.center()
			var ang := atan2(w.y - c.y, w.x - c.x) - atan2(drag_start_world.y - c.y, drag_start_world.x - c.x)
			if mm.shift_pressed:
				ang = round(ang / (PI / 12.0)) * (PI / 12.0)
			var p := drag_orig_piece.duplicate_piece()
			p.rotate_around_center(ang, _solve_homography)
			pieces[selected_piece_idx] = p
			_recompute_atlas_bounds()
			_redraw_all()
		elif drag_mode == DragMode.SCALE_CORNER and selected_piece_idx >= 0:
			var opp := (active_handle_idx + 2) & 3
			var pivot := drag_orig_piece.corners[opp]
			var orig_d := drag_orig_piece.corners[active_handle_idx] - pivot
			var cur_d := w - pivot
			var s := clampf(cur_d.dot(orig_d) / maxf(1.0, orig_d.length_squared()), 0.02, 64.0)
			var trial := PackedVector2Array()
			for i in 4:
				trial.append(Vector2(maxf(0.0, pivot.x + (drag_orig_piece.corners[i].x - pivot.x)*s), maxf(0.0, pivot.y + (drag_orig_piece.corners[i].y - pivot.y)*s)))
			if _is_convex_quad(trial):
				pieces[selected_piece_idx].corners = trial
				pieces[selected_piece_idx].update_cache(_solve_homography)
				_recompute_atlas_bounds()
				_redraw_all()
		elif drag_mode == DragMode.WARP_CORNER and selected_piece_idx >= 0:
			var d := w - drag_start_world
			if mm.shift_pressed:
				if absf(d.x) >= absf(d.y):
					d.y = 0.0
				else:
					d.x = 0.0
			var trial := drag_orig_piece.corners.duplicate()
			trial[active_handle_idx] = Vector2(maxf(0.0, trial[active_handle_idx].x + d.x), maxf(0.0, trial[active_handle_idx].y + d.y))
			if _is_convex_quad(trial):
				pieces[selected_piece_idx].corners = trial
				pieces[selected_piece_idx].update_cache(_solve_homography)
				_recompute_atlas_bounds()
				_redraw_all()

func _on_source_gui_input(ev: InputEvent) -> void:
	if ev is InputEventMouseButton:
		var mb := ev as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP or mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			if mb.pressed:
				var factor := 1.15 if mb.button_index == MOUSE_BUTTON_WHEEL_UP else (1.0 / 1.15)
				var before := _src_screen_to_world(mb.position)
				src_zoom = clampf(src_zoom * factor, 0.1, 32.0)
				src_cam = before - mb.position / src_zoom
				_redraw_all()
			return
		if mb.button_index == MOUSE_BUTTON_MIDDLE or (mb.button_index == MOUSE_BUTTON_LEFT and space_held):
			if mb.pressed:
				drag_mode = DragMode.PAN_SOURCE
				drag_start_screen = mb.position
				drag_orig_cam = src_cam
			else:
				drag_mode = DragMode.NONE
			return
		if active_source_idx < 0:
			return

		if curve_edit_active:
			if mb.button_index == MOUSE_BUTTON_LEFT:
				if not mb.pressed:
					drag_mode = DragMode.NONE
					return
				for m in 4:
					if mb.position.distance_to(_src_world_to_screen(curve_mids[m])) <= 10.0:
						drag_mode = DragMode.SOURCE_CURVE_MID
						active_handle_idx = m
						drag_orig_curve_mids = curve_mids.duplicate()
						return
				for c in 4:
					if mb.position.distance_to(_src_world_to_screen(curve_corners[c])) <= 10.0:
						drag_mode = DragMode.SOURCE_QUAD_CORNER
						active_handle_idx = c
						drag_orig_curve_corners = curve_corners.duplicate()
						drag_orig_curve_mids = curve_mids.duplicate()
						return
			elif mb.button_index == MOUSE_BUTTON_RIGHT and mb.pressed:
				for m in 4:
					if mb.position.distance_to(_src_world_to_screen(curve_mids[m])) <= 10.0:
						curve_mids[m] = curve_corners[m].lerp(curve_corners[(m+1)&3], 0.5)
						_redraw_all()
						return
				curve_edit_active = false
				current_poly = PackedVector2Array([curve_corners[0], curve_corners[1], curve_corners[2]])
				_update_ui_buttons()
				_redraw_all()
			return

		if mb.button_index == MOUSE_BUTTON_RIGHT and mb.pressed:
			if current_poly.size() > 0:
				current_poly.remove_at(current_poly.size() - 1)
				_redraw_all()
		elif mb.button_index == MOUSE_BUTTON_LEFT and mb.pressed:
			var pt := _compute_snapped_source_point(mb.position)
			if rip_mode == RipMode.POLYGON and current_poly.size() >= 3:
				if mb.position.distance_to(_src_world_to_screen(current_poly[0])) <= 10.0:
					_commit_current_polygon()
					return
			current_poly.append(pt)
			if rip_mode == RipMode.QUAD_UNWARP and current_poly.size() == 4:
				_commit_current_polygon()
			elif rip_mode == RipMode.CURVED_UNWARP and current_poly.size() == 4:
				_begin_curved_edit(_order_quad_corners(current_poly))
			else:
				_redraw_all()

	elif ev is InputEventMouseMotion:
		var mm := ev as InputEventMouseMotion
		var w := _src_screen_to_world(mm.position)
		lbl_cursor.text = "Src (%d, %d)  %d%%" % [int(floor(w.x)), int(floor(w.y)), int(round(src_zoom * 100.0))]
		if drag_mode == DragMode.PAN_SOURCE:
			src_cam = drag_orig_cam - (mm.position - drag_start_screen) / src_zoom
			_redraw_all()
		elif drag_mode == DragMode.SOURCE_CURVE_MID and curve_edit_active:
			var pt := _compute_snapped_source_point(mm.position)
			var delta := pt - drag_orig_curve_mids[active_handle_idx]
			curve_mids[active_handle_idx] = pt
			if mm.shift_pressed:
				var opp := (active_handle_idx + 2) & 3
				curve_mids[opp] = drag_orig_curve_mids[opp] + delta
			_redraw_all()
		elif drag_mode == DragMode.SOURCE_QUAD_CORNER and curve_edit_active:
			var pt := _compute_snapped_source_point(mm.position)
			var c := active_handle_idx
			var prev_e := (c + 3) & 3
			var off_a := drag_orig_curve_mids[c] - drag_orig_curve_corners[c].lerp(drag_orig_curve_corners[(c+1)&3], 0.5)
			var off_b := drag_orig_curve_mids[prev_e] - drag_orig_curve_corners[prev_e].lerp(drag_orig_curve_corners[c], 0.5)
			curve_corners[c] = pt
			curve_mids[c] = curve_corners[c].lerp(curve_corners[(c+1)&3], 0.5) + off_a
			curve_mids[prev_e] = curve_corners[prev_e].lerp(curve_corners[c], 0.5) + off_b
			_redraw_all()
		else:
			source_canvas.queue_redraw()

func _unhandled_key_input(ev: InputEvent) -> void:
	if ev is InputEventKey:
		var kev := ev as InputEventKey
		if kev.keycode == KEY_SPACE:
			space_held = kev.pressed
			return
		if not kev.pressed:
			return
		if kev.ctrl_pressed:
			match kev.keycode:
				KEY_O: $OpenDialog.popup_centered()
				KEY_S:
					if not pieces.is_empty():
						$SaveDialog.popup_centered()
				KEY_Z: _do_undo()
				KEY_Y: _do_redo()
			return
		match kev.keycode:
			KEY_ESCAPE:
				if curve_edit_active:
					curve_edit_active = false
					current_poly.clear()
				elif current_poly.size() > 0:
					current_poly.clear()
				else:
					selected_piece_idx = -1
				_update_ui_buttons()
				_redraw_all()
			KEY_ENTER, KEY_KP_ENTER:
				if curve_edit_active:
					_commit_curved_patch()
				elif current_poly.size() >= 3:
					_commit_current_polygon()
			KEY_C:
				if curve_edit_active:
					_trigger_auto_curve()
				elif current_poly.size() >= 4:
					_begin_curved_edit(_fit_auto_perspective_quad(current_poly))
			KEY_A:
				if current_poly.size() >= 4:
					_commit_current_polygon(true)
				elif selected_piece_idx >= 0:
					_auto_rect_selected_piece()
			KEY_W:
				atlas_tool = AtlasToolMode.PERSPECTIVE if atlas_tool == AtlasToolMode.TRANSFORM else AtlasToolMode.TRANSFORM
				_update_ui_buttons()
				_redraw_all()
			KEY_R: _rotate_selected_90(kev.shift_pressed)
			KEY_P: _auto_pack_atlas()
			KEY_T: _trim_origin()
			KEY_DELETE, KEY_BACKSPACE:
				if current_poly.size() > 0:
					current_poly.remove_at(current_poly.size() - 1)
					_redraw_all()
				elif selected_piece_idx >= 0:
					_delete_selected_piece()
			KEY_F:
				if active_source_idx >= 0:
					_fit_viewport(sources[active_source_idx].img.get_width(), sources[active_source_idx].img.get_height(), source_canvas.size, false)
				if atlas_w > 0:
					_fit_viewport(atlas_w, atlas_h, atlas_canvas.size, true)
				_redraw_all()

# ==============================================================================
# Toolbar Helpers, Packing & Undo/Redo
# ==============================================================================

func _push_undo() -> void:
	var snap: Array[AtlasPiece] = []
	for p in pieces:
		snap.append(p.duplicate_piece())
	undo_stack.append(snap)
	if undo_stack.size() > 48:
		undo_stack.pop_front()
	redo_stack.clear()

func _do_undo() -> void:
	if undo_stack.is_empty():
		return
	var cur: Array[AtlasPiece] = []
	for p in pieces:
		cur.append(p.duplicate_piece())
	redo_stack.append(cur)
	pieces = undo_stack.pop_back()
	selected_piece_idx = mini(selected_piece_idx, pieces.size() - 1)
	_recompute_atlas_bounds()
	_update_ui_buttons()
	_redraw_all()

func _do_redo() -> void:
	if redo_stack.is_empty():
		return
	var cur: Array[AtlasPiece] = []
	for p in pieces:
		cur.append(p.duplicate_piece())
	undo_stack.append(cur)
	pieces = redo_stack.pop_back()
	selected_piece_idx = mini(selected_piece_idx, pieces.size() - 1)
	_recompute_atlas_bounds()
	_update_ui_buttons()
	_redraw_all()

func _cycle_rip_mode() -> void:
	rip_mode = ((rip_mode + 1) % 3) as RipMode
	current_poly.clear()
	curve_edit_active = false
	_update_ui_buttons()
	_redraw_all()

func _cycle_inset() -> void:
	if inset_px == 0.0:
		inset_px = 0.5
	elif inset_px == 0.5:
		inset_px = 1.0
	elif inset_px == 1.0:
		inset_px = 2.0
	else:
		inset_px = 0.0
	_update_ui_buttons()

func _cycle_padding() -> void:
	if atlas_padding == 0:
		atlas_padding = 2
	elif atlas_padding == 2:
		atlas_padding = 4
	elif atlas_padding == 4:
		atlas_padding = 8
	else:
		atlas_padding = 0
	_update_ui_buttons()

func _auto_rect_selected_piece() -> void:
	if selected_piece_idx < 0:
		return
	_push_undo()
	pieces[selected_piece_idx].auto_rectify(_solve_homography)
	_recompute_atlas_bounds()
	_redraw_all()

func _rotate_selected_90(ccw: bool) -> void:
	if selected_piece_idx < 0:
		return
	_push_undo()
	pieces[selected_piece_idx].rotate_around_center(-PI * 0.5 if ccw else PI * 0.5, _solve_homography)
	_recompute_atlas_bounds()
	_redraw_all()

func _delete_selected_piece() -> void:
	if selected_piece_idx < 0:
		return
	_push_undo()
	pieces.remove_at(selected_piece_idx)
	selected_piece_idx = mini(selected_piece_idx, pieces.size() - 1)
	_recompute_atlas_bounds()
	_update_ui_buttons()
	_redraw_all()

func _trim_origin() -> void:
	if pieces.is_empty():
		return
	var min_x := 999999
	var min_y := 999999
	for p in pieces:
		min_x = mini(min_x, p.bbox.position.x)
		min_y = mini(min_y, p.bbox.position.y)
	var delta := Vector2(-(min_x - atlas_padding), -(min_y - atlas_padding))
	if delta == Vector2.ZERO:
		return
	_push_undo()
	for p in pieces:
		p.translate(delta, _solve_homography)
	_recompute_atlas_bounds()
	_redraw_all()

func _auto_pack_atlas() -> void:
	if pieces.is_empty():
		return
	_push_undo()
	var order: Array[int] = []
	for i in pieces.size():
		order.append(i)
	order.sort_custom(func(a: int, b: int): return pieces[a].bbox.size.y > pieces[b].bbox.size.y)
	var max_pw := 0
	var total_area := 0
	for p in pieces:
		max_pw = maxi(max_pw, p.bbox.size.x + atlas_padding * 2)
		total_area += (p.bbox.size.x + atlas_padding) * (p.bbox.size.y + atlas_padding)
	var cand_w := _next_pow2(maxi(max_pw, int(ceil(sqrt(float(total_area)) * 1.15))))
	var cx := atlas_padding
	var cy := atlas_padding
	var shelf_h := 0
	for idx in order:
		var p := pieces[idx]
		var pw := p.bbox.size.x
		var ph := p.bbox.size.y
		if cx + pw + atlas_padding > cand_w:
			cx = atlas_padding
			cy += shelf_h + atlas_padding
			shelf_h = 0
		p.translate(Vector2(cx - p.bbox.position.x, cy - p.bbox.position.y), _solve_homography)
		cx += pw + atlas_padding
		shelf_h = maxi(shelf_h, ph)
	_recompute_atlas_bounds()
	_fit_viewport(atlas_w, atlas_h, atlas_canvas.size, true)
	_redraw_all()

func _on_tab_changed(tab: int) -> void:
	active_source_idx = tab
	current_poly.clear()
	curve_edit_active = false
	if active_source_idx >= 0 and active_source_idx < sources.size():
		var img := sources[active_source_idx].img
		_fit_viewport(img.get_width(), img.get_height(), source_canvas.size, false)
	_update_ui_buttons()
	_redraw_all()

func _on_tab_closed(tab: int) -> void:
	sources.remove_at(tab)
	source_tabs.remove_tab(tab)
	active_source_idx = source_tabs.current_tab if sources.size() > 0 else -1
	current_poly.clear()
	curve_edit_active = false
	_update_ui_buttons()
	_redraw_all()

func _update_ui_buttons() -> void:
	var has_pieces := not pieces.is_empty()
	var has_sel := selected_piece_idx >= 0 and selected_piece_idx < pieces.size()
	$VBox/TopBar/BtnExport.disabled = not has_pieces
	$VBox/TopBar/BtnPack.disabled = not has_pieces
	$VBox/TopBar/BtnTrim.disabled = not has_pieces
	$VBox/TopBar/BtnMode.text = ["Rip: Poly", "Rip: Quad", "Rip: Curved"][rip_mode]
	$VBox/TopBar/BtnAutoPersp.text = "Auto-Persp: ON" if auto_persp_poly else "Auto-Persp: OFF"
	$VBox/TopBar/BtnAutoCurve.visible = curve_edit_active
	$VBox/TopBar/BtnCommitCurve.visible = curve_edit_active
	$VBox/TopBar/BtnInset.text = "Inset: %.1f" % inset_px
	$VBox/TopBar/BtnFilter.text = "Filt: Near" if use_nearest else "Filt: Lin"
	$VBox/TopBar/BtnPoT.text = "PoT: ON" if pot_sizing else "PoT: Tight"
	$VBox/TopBar/BtnPad.text = "Pad: %dpx" % atlas_padding

	$VBox/Split/LeftBox/AtlasBar/BtnToolTrans.button_pressed = (atlas_tool == AtlasToolMode.TRANSFORM)
	$VBox/Split/LeftBox/AtlasBar/BtnToolPersp.button_pressed = (atlas_tool == AtlasToolMode.PERSPECTIVE)
	$VBox/Split/LeftBox/AtlasBar/BtnAutoRect.disabled = not has_sel
	$VBox/Split/LeftBox/AtlasBar/BtnRot90.disabled = not has_sel
	$VBox/Split/LeftBox/AtlasBar/BtnFlipH.disabled = not has_sel
	$VBox/Split/LeftBox/AtlasBar/BtnFlipV.disabled = not has_sel
	$VBox/Split/LeftBox/AtlasBar/BtnReset.disabled = not has_sel
	$VBox/Split/LeftBox/AtlasBar/BtnDelete.disabled = not has_sel
