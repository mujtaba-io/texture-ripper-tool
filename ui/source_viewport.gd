class_name SourceViewport
extends Control

signal commit_polygon_requested(force_auto_persp: bool)
signal begin_curved_edit_requested(ordered_corners: PackedVector2Array)
signal curve_state_changed
signal cursor_moved(text: String)

enum RipMode { POLYGON, QUAD_UNWARP, CURVED_UNWARP }
enum DragMode { NONE, PAN, CURVE_CORNER, CURVE_MID }

var active_source: RipperModels.SourceImage = null
var rip_mode := RipMode.POLYGON
var auto_persp_poly := false
var use_nearest := false
var pixel_snap := true
var edge_magnet := false
var space_held := false

var cam := Vector2.ZERO
var zoom := 1.0

var current_poly := PackedVector2Array()
var curve_edit_active := false
var curve_corners := PackedVector2Array([Vector2.ZERO, Vector2.ZERO, Vector2.ZERO, Vector2.ZERO])
var curve_mids := PackedVector2Array([Vector2.ZERO, Vector2.ZERO, Vector2.ZERO, Vector2.ZERO])

var _drag_mode := DragMode.NONE
var _active_handle := -1
var _drag_start_screen := Vector2.ZERO
var _drag_orig_cam := Vector2.ZERO
var _drag_orig_corners := PackedVector2Array()
var _drag_orig_mids := PackedVector2Array()

func _ready() -> void:
	clip_contents = true
	mouse_filter = Control.MOUSE_FILTER_PASS
	draw.connect(_draw_canvas)
	gui_input.connect(_on_gui_input)

func world_to_screen(wpos: Vector2) -> Vector2:
	return (wpos - cam) * zoom

func screen_to_world(spos: Vector2) -> Vector2:
	return cam + spos / zoom

func fit_view() -> void:
	if active_source == null or size.x <= 40:
		return
	var w := active_source.img.get_width()
	var h := active_source.img.get_height()
	zoom = clampf(minf((size.x - 64.0) / w, (size.y - 64.0) / h), 0.1, 16.0)
	cam = Vector2((w - size.x / zoom) * 0.5, (h - size.y / zoom) * 0.5)
	queue_redraw()

func begin_curved_edit(ordered_corners: PackedVector2Array) -> void:
	curve_corners = ordered_corners.duplicate()
	curve_mids.resize(4)
	for e in 4:
		curve_mids[e] = curve_corners[e].lerp(curve_corners[(e + 1) & 3], 0.5)
	curve_edit_active = true
	current_poly.clear()
	curve_state_changed.emit()
	queue_redraw()

func _compute_snapped_point(spos: Vector2) -> Vector2:
	var w := screen_to_world(spos)
	if active_source == null:
		return w
	var img := active_source.img
	w.x = clampf(w.x, 0.0, img.get_width())
	w.y = clampf(w.y, 0.0, img.get_height())
	if edge_magnet:
		var bytes := img.get_data()
		var iw := img.get_width()
		var ih := img.get_height()
		var ix := clampi(int(round(w.x)), 1, iw - 2)
		var iy := clampi(int(round(w.y)), 1, ih - 2)
		var best := 36.0
		var bx := ix; var by := iy; var snapped := false
		for y in range(maxi(1, iy - 6), mini(ih - 2, iy + 6) + 1):
			for x in range(maxi(1, ix - 6), mini(iw - 2, ix + 6) + 1):
				var g := ImageProcessor.sobel_grad(bytes, iw, ih, x, y) / (1.0 + 0.18 * Vector2(x - ix, y - iy).length())
				if g > best:
					best = g; bx = x; by = y; snapped = true
		if snapped:
			return Vector2(bx, by)
	if pixel_snap:
		w = w.round()
	return w

func _draw_canvas() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), Color(0.32, 0.32, 0.34))
	if active_source == null:
		draw_string(ThemeDB.fallback_font, Vector2(24, 36), "Source Images (None loaded) — Click 'Open...' or press Ctrl+O.", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, Color(0.85, 0.85, 0.85))
		return

	texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST if (use_nearest or zoom >= 2.0) else CanvasItem.TEXTURE_FILTER_LINEAR
	var tl := world_to_screen(Vector2.ZERO)
	var br := world_to_screen(Vector2(active_source.img.get_width(), active_source.img.get_height()))
	draw_texture_rect(active_source.tex, Rect2(tl, br - tl), false)
	draw_rect(Rect2(tl, br - tl), Color(0.2, 0.2, 0.2), false, 1.0)

	for poly in active_source.ripped_polys:
		for i in poly.size():
			draw_line(world_to_screen(poly[i]), world_to_screen(poly[(i + 1) % poly.size()]), Color(0.1, 0.8, 0.2, 0.65), 1.5)

	if curve_edit_active:
		var sub_col := Color(0.2, 0.75, 0.95, 0.65)
		for iv in range(1, 3):
			var v := float(iv) / 3.0
			var prev := world_to_screen(GeometryMath.eval_coons_patch(curve_corners, curve_mids, 0.0, v))
			for step in range(1, 29):
				var cur := world_to_screen(GeometryMath.eval_coons_patch(curve_corners, curve_mids, float(step) / 28.0, v))
				draw_line(prev, cur, sub_col, 1.0)
				prev = cur
		for iu in range(1, 6):
			var u := float(iu) / 6.0
			var prev := world_to_screen(GeometryMath.eval_coons_patch(curve_corners, curve_mids, u, 0.0))
			for step in range(1, 29):
				var cur := world_to_screen(GeometryMath.eval_coons_patch(curve_corners, curve_mids, u, float(step) / 28.0))
				draw_line(prev, cur, sub_col, 1.0)
				prev = cur
		for e in 4:
			var prev := world_to_screen(curve_corners[e])
			for step in range(1, 29):
				var cur := world_to_screen(GeometryMath.eval_quad_bezier_mid(curve_corners[e], curve_mids[e], curve_corners[(e + 1) & 3], float(step) / 28.0))
				draw_line(prev, cur, Color(0.22, 0.78, 0.98), 2.5)
				prev = cur
		for c in 4:
			var cp := world_to_screen(curve_corners[c])
			draw_rect(Rect2(cp - Vector2(5, 5), Vector2(10, 10)), Color.WHITE)
			draw_rect(Rect2(cp - Vector2(5, 5), Vector2(10, 10)), Color(0.0, 0.35, 0.85), false, 1.5)
		for m in 4:
			var mp := world_to_screen(curve_mids[m])
			draw_circle(mp, 6.5, Color(1.0, 0.95, 0.0))
			draw_arc(mp, 6.5, 0, TAU, 16, Color.BLACK, 1.5)

	var snap_s := world_to_screen(_compute_snapped_point(get_local_mouse_position()))
	if current_poly.size() > 0:
		for i in range(current_poly.size() - 1):
			draw_line(world_to_screen(current_poly[i]), world_to_screen(current_poly[i + 1]), Color(0.1, 0.55, 1.0), 2.0)
		draw_line(world_to_screen(current_poly[current_poly.size() - 1]), snap_s, Color(0.95, 0.45, 0.05), 1.5)
		if (rip_mode == RipMode.QUAD_UNWARP or rip_mode == RipMode.CURVED_UNWARP) and current_poly.size() == 3:
			draw_line(snap_s, world_to_screen(current_poly[0]), Color(0.1, 0.85, 0.2), 1.5)
		if rip_mode == RipMode.POLYGON and auto_persp_poly and current_poly.size() >= 4:
			var pq := GeometryMath.fit_auto_perspective_quad(current_poly)
			for e in 4:
				draw_line(world_to_screen(pq[e]), world_to_screen(pq[(e + 1) & 3]), Color(1.0, 0.88, 0.25), 1.5)
		for i in current_poly.size():
			var vp := world_to_screen(current_poly[i])
			draw_rect(Rect2(vp - Vector2(4, 4), Vector2(8, 8)), Color.GREEN if i == 0 else Color.WHITE)

func _on_gui_input(ev: InputEvent) -> void:
	if ev is InputEventMouseButton:
		var mb := ev as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP or mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			if mb.pressed:
				var factor := 1.15 if mb.button_index == MOUSE_BUTTON_WHEEL_UP else (1.0 / 1.15)
				var before := screen_to_world(mb.position)
				zoom = clampf(zoom * factor, 0.1, 32.0)
				cam = before - mb.position / zoom
				queue_redraw()
			return
		if mb.button_index == MOUSE_BUTTON_MIDDLE or (mb.button_index == MOUSE_BUTTON_LEFT and space_held):
			if mb.pressed:
				_drag_mode = DragMode.PAN
				_drag_start_screen = mb.position
				_drag_orig_cam = cam
			else:
				_drag_mode = DragMode.NONE
			return
		if active_source == null:
			return

		if curve_edit_active:
			if mb.button_index == MOUSE_BUTTON_LEFT:
				if not mb.pressed:
					_drag_mode = DragMode.NONE
					return
				for m in 4:
					if mb.position.distance_to(world_to_screen(curve_mids[m])) <= 10.0:
						_drag_mode = DragMode.CURVE_MID
						_active_handle = m
						_drag_orig_mids = curve_mids.duplicate()
						return
				for c in 4:
					if mb.position.distance_to(world_to_screen(curve_corners[c])) <= 10.0:
						_drag_mode = DragMode.CURVE_CORNER
						_active_handle = c
						_drag_orig_corners = curve_corners.duplicate()
						_drag_orig_mids = curve_mids.duplicate()
						return
			elif mb.button_index == MOUSE_BUTTON_RIGHT and mb.pressed:
				for m in 4:
					if mb.position.distance_to(world_to_screen(curve_mids[m])) <= 10.0:
						curve_mids[m] = curve_corners[m].lerp(curve_corners[(m + 1) & 3], 0.5)
						queue_redraw()
						return
				curve_edit_active = false
				current_poly = PackedVector2Array([curve_corners[0], curve_corners[1], curve_corners[2]])
				curve_state_changed.emit()
				queue_redraw()
			return

		if mb.button_index == MOUSE_BUTTON_RIGHT and mb.pressed:
			if current_poly.size() > 0:
				current_poly.remove_at(current_poly.size() - 1)
				queue_redraw()
		elif mb.button_index == MOUSE_BUTTON_LEFT and mb.pressed:
			var pt := _compute_snapped_point(mb.position)
			if rip_mode == RipMode.POLYGON and current_poly.size() >= 3:
				if mb.position.distance_to(world_to_screen(current_poly[0])) <= 10.0:
					commit_polygon_requested.emit(false)
					return
			current_poly.append(pt)
			if rip_mode == RipMode.QUAD_UNWARP and current_poly.size() == 4:
				commit_polygon_requested.emit(false)
			elif rip_mode == RipMode.CURVED_UNWARP and current_poly.size() == 4:
				begin_curved_edit_requested.emit(GeometryMath.order_quad_corners(current_poly))
			else:
				queue_redraw()

	elif ev is InputEventMouseMotion:
		var mm := ev as InputEventMouseMotion
		var w := screen_to_world(mm.position)
		cursor_moved.emit("Src (%d, %d)  %d%%" % [int(floor(w.x)), int(floor(w.y)), int(round(zoom * 100.0))])
		if _drag_mode == DragMode.PAN:
			cam = _drag_orig_cam - (mm.position - _drag_start_screen) / zoom
			queue_redraw()
		elif _drag_mode == DragMode.CURVE_MID and curve_edit_active:
			var pt := _compute_snapped_point(mm.position)
			var delta := pt - _drag_orig_mids[_active_handle]
			curve_mids[_active_handle] = pt
			if mm.shift_pressed:
				var opp := (_active_handle + 2) & 3
				curve_mids[opp] = _drag_orig_mids[opp] + delta
			queue_redraw()
		elif _drag_mode == DragMode.CURVE_CORNER and curve_edit_active:
			var pt := _compute_snapped_point(mm.position)
			var c := _active_handle
			var prev_e := (c + 3) & 3
			var off_a := _drag_orig_mids[c] - _drag_orig_corners[c].lerp(_drag_orig_corners[(c + 1) & 3], 0.5)
			var off_b := _drag_orig_mids[prev_e] - _drag_orig_corners[prev_e].lerp(_drag_orig_corners[c], 0.5)
			curve_corners[c] = pt
			curve_mids[c] = curve_corners[c].lerp(curve_corners[(c + 1) & 3], 0.5) + off_a
			curve_mids[prev_e] = curve_corners[prev_e].lerp(curve_corners[c], 0.5) + off_b
			queue_redraw()
		else:
			queue_redraw()
