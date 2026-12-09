class_name AtlasViewport
extends Control

signal piece_selected(idx: int)
signal piece_modified
signal push_undo_requested
signal cursor_moved(text: String)

enum ToolMode { TRANSFORM, PERSPECTIVE }
enum DragMode { NONE, PAN, MOVE, SCALE, ROTATE, WARP }

var tool_mode := ToolMode.TRANSFORM
var use_nearest := false
var cam := Vector2(-32, -32)
var zoom := 1.0
var space_held := false

var pieces: Array[RipperModels.AtlasPiece] = []
var global_filters: FilterStack = null
var selected_idx := -1
var atlas_w := 0
var atlas_h := 0
var tight_w := 0
var tight_h := 0

var _shader: Shader
var _piece_layer: Node2D
var _overlay: Control
var _piece_quads: Array[ColorRect] = []

var _drag_mode := DragMode.NONE
var _active_handle := -1
var _drag_start_screen := Vector2.ZERO
var _drag_start_world := Vector2.ZERO
var _drag_orig_cam := Vector2.ZERO
var _drag_orig_piece: RipperModels.AtlasPiece

func _ready() -> void:
	clip_contents = true
	mouse_filter = Control.MOUSE_FILTER_PASS
	_shader = load("res://shaders/piece_homography.gdshader")

	_piece_layer = Node2D.new()
	add_child(_piece_layer)

	_overlay = Control.new()
	_overlay.set_anchors_preset(Control.PRESET_FULL_RECT)
	_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_overlay)

	draw.connect(_draw_backdrop)
	_overlay.draw.connect(_draw_overlay)
	gui_input.connect(_on_gui_input)

func world_to_screen(wpos: Vector2) -> Vector2:
	return (wpos - cam) * zoom

func screen_to_world(spos: Vector2) -> Vector2:
	return cam + spos / zoom

func fit_view() -> void:
	if atlas_w <= 0 or atlas_h <= 0 or size.x <= 40:
		return
	zoom = clampf(minf((size.x - 64.0) / atlas_w, (size.y - 64.0) / atlas_h), 0.1, 16.0)
	cam = Vector2((atlas_w - size.x / zoom) * 0.5, (atlas_h - size.y / zoom) * 0.5)
	redraw()

func redraw() -> void:
	_sync_piece_nodes()
	queue_redraw()
	_overlay.queue_redraw()

func _sync_piece_nodes() -> void:
	while _piece_quads.size() > pieces.size():
		_piece_quads.pop_back().queue_free()

	while _piece_quads.size() < pieces.size():
		var rect := ColorRect.new()
		rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
		var mat := ShaderMaterial.new()
		mat.shader = _shader
		rect.material = mat
		_piece_layer.add_child(rect)
		_piece_quads.append(rect)

	for i in pieces.size():
		var p := pieces[i]
		var rect := _piece_quads[i]
		var ptl := world_to_screen(Vector2(p.bbox.position))
		var pbr := world_to_screen(Vector2(p.bbox.end))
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

		var packed := FilterStack.pack_for_shader(p.filters, global_filters)
		mat.set_shader_parameter("filter_count", packed["count"])
		mat.set_shader_parameter("filter_types", packed["types"])
		mat.set_shader_parameter("filter_params", packed["params"])

func _draw_backdrop() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), Color(0.32, 0.32, 0.34))
	if atlas_w <= 0 or atlas_h <= 0:
		draw_string(ThemeDB.fallback_font, Vector2(24, 36), "Texture Atlas (Empty) — Rip a region from a source image on the right.", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, Color(0.85, 0.85, 0.85))
		return
	var tl := world_to_screen(Vector2.ZERO)
	var br := world_to_screen(Vector2(atlas_w, atlas_h))
	draw_rect(Rect2(tl, br - tl), Color(0.75, 0.75, 0.75))

func _draw_overlay() -> void:
	if atlas_w <= 0 or atlas_h <= 0:
		return
	var tl := world_to_screen(Vector2.ZERO)
	var br := world_to_screen(Vector2(atlas_w, atlas_h))

	for i in pieces.size():
		var p := pieces[i]
		if i != selected_idx:
			for e in 4:
				_overlay.draw_line(world_to_screen(p.corners[e]), world_to_screen(p.corners[(e + 1) & 3]), Color(0.35, 0.35, 0.35, 0.5), 1.0)
		# Small "FX" badge on pieces with local modifiers
		if p.filters.active_count() > 0:
			var badge_pos := world_to_screen(Vector2(p.bbox.position)) + Vector2(4, 14)
			_overlay.draw_rect(Rect2(badge_pos - Vector2(2, 11), Vector2(22, 14)), Color(0.1, 0.55, 0.9, 0.85))
			_overlay.draw_string(ThemeDB.fallback_font, badge_pos, "FX", HORIZONTAL_ALIGNMENT_LEFT, -1, 10, Color.WHITE)

	if tight_w != atlas_w or tight_h != atlas_h:
		var tbr := world_to_screen(Vector2(tight_w, tight_h))
		_overlay.draw_rect(Rect2(tl, tbr - tl), Color(1.0, 0.88, 0.25, 0.8), false, 1.0)
	_overlay.draw_rect(Rect2(tl, br - tl), Color(0.2, 0.2, 0.2), false, 1.5)

	if selected_idx >= 0 and selected_idx < pieces.size():
		var p := pieces[selected_idx]
		var is_persp := (tool_mode == ToolMode.PERSPECTIVE)
		var col := Color(0.95, 0.45, 0.05) if is_persp else Color(0.1, 0.55, 1.0)
		var sc := PackedVector2Array()
		for k in 4:
			sc.append(world_to_screen(p.corners[k]))
		for e in 4:
			_overlay.draw_line(sc[e], sc[(e + 1) & 3], col, 2.0)

		if not is_persp:
			var handles := _get_rotation_handle_screen(p)
			_overlay.draw_line(handles[0], handles[1], col, 1.5)
			_overlay.draw_circle(handles[1], 6.0, Color.WHITE)
			_overlay.draw_arc(handles[1], 6.0, 0, TAU, 16, col, 2.0)

		for k in 4:
			if is_persp:
				_overlay.draw_circle(sc[k], 6.0, Color.WHITE)
				_overlay.draw_arc(sc[k], 6.0, 0, TAU, 16, col, 2.0)
			else:
				_overlay.draw_rect(Rect2(sc[k] - Vector2(5, 5), Vector2(10, 10)), Color.WHITE)
				_overlay.draw_rect(Rect2(sc[k] - Vector2(5, 5), Vector2(10, 10)), col, false, 1.5)

func _get_rotation_handle_screen(p: RipperModels.AtlasPiece) -> Array[Vector2]:
	var top_mid := (p.corners[0] + p.corners[1]) * 0.5
	var edge := p.corners[1] - p.corners[0]
	var norm := Vector2(edge.y, -edge.x).normalized() if edge.length() > 1e-5 else Vector2(0, -1)
	if norm.dot(top_mid - p.center()) < 0.0:
		norm = -norm
	var base := world_to_screen(top_mid)
	return [base, base + norm * 24.0]

func _on_gui_input(ev: InputEvent) -> void:
	if ev is InputEventMouseButton:
		var mb := ev as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP or mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			if mb.pressed:
				var factor := 1.15 if mb.button_index == MOUSE_BUTTON_WHEEL_UP else (1.0 / 1.15)
				var before := screen_to_world(mb.position)
				zoom = clampf(zoom * factor, 0.1, 32.0)
				cam = before - mb.position / zoom
				redraw()
			return
		if mb.button_index == MOUSE_BUTTON_MIDDLE or (mb.button_index == MOUSE_BUTTON_LEFT and space_held):
			if mb.pressed:
				_drag_mode = DragMode.PAN
				_drag_start_screen = mb.position
				_drag_orig_cam = cam
			else:
				_drag_mode = DragMode.NONE
			return
		if mb.button_index == MOUSE_BUTTON_LEFT:
			if not mb.pressed:
				if _drag_mode != DragMode.NONE:
					_drag_mode = DragMode.NONE
					piece_modified.emit()
				return
			if selected_idx >= 0 and selected_idx < pieces.size():
				var p := pieces[selected_idx]
				if tool_mode == ToolMode.TRANSFORM:
					var rh := _get_rotation_handle_screen(p)[1]
					if mb.position.distance_to(rh) <= 10.0:
						push_undo_requested.emit()
						_drag_mode = DragMode.ROTATE
						_drag_start_world = screen_to_world(mb.position)
						_drag_orig_piece = p.duplicate_piece()
						return
				for k in 4:
					if mb.position.distance_to(world_to_screen(p.corners[k])) <= 10.0:
						push_undo_requested.emit()
						_active_handle = k
						_drag_mode = DragMode.WARP if (tool_mode == ToolMode.PERSPECTIVE or mb.ctrl_pressed) else DragMode.SCALE
						_drag_start_world = screen_to_world(mb.position)
						_drag_orig_piece = p.duplicate_piece()
						return
			var wpos := screen_to_world(mb.position)
			var hit := -1
			for i in range(pieces.size() - 1, -1, -1):
				if Geometry2D.is_point_in_polygon(wpos, pieces[i].corners):
					hit = i
					break
			selected_idx = hit
			piece_selected.emit(hit)
			if hit >= 0:
				push_undo_requested.emit()
				_drag_mode = DragMode.MOVE
				_drag_start_screen = mb.position
				_drag_orig_piece = pieces[hit].duplicate_piece()
			redraw()

	elif ev is InputEventMouseMotion:
		var mm := ev as InputEventMouseMotion
		var w := screen_to_world(mm.position)
		cursor_moved.emit("Atlas (%d, %d)  %d%%" % [int(floor(w.x)), int(floor(w.y)), int(round(zoom * 100.0))])
		if _drag_mode == DragMode.PAN:
			cam = _drag_orig_cam - (mm.position - _drag_start_screen) / zoom
			redraw()
		elif _drag_mode == DragMode.MOVE and selected_idx >= 0:
			var delta: Vector2 = ((mm.position - _drag_start_screen) / zoom).round()
			var p := _drag_orig_piece.duplicate_piece()
			p.translate(delta)
			p.clamp_non_negative()
			pieces[selected_idx] = p
			piece_modified.emit()
		elif _drag_mode == DragMode.ROTATE and selected_idx >= 0:
			var c := _drag_orig_piece.center()
			var ang := atan2(w.y - c.y, w.x - c.x) - atan2(_drag_start_world.y - c.y, _drag_start_world.x - c.x)
			if mm.shift_pressed:
				ang = round(ang / (PI / 12.0)) * (PI / 12.0)
			var p := _drag_orig_piece.duplicate_piece()
			p.rotate_around_center(ang)
			pieces[selected_idx] = p
			piece_modified.emit()
		elif _drag_mode == DragMode.SCALE and selected_idx >= 0:
			var opp := (_active_handle + 2) & 3
			var pivot := _drag_orig_piece.corners[opp]
			var orig_d := _drag_orig_piece.corners[_active_handle] - pivot
			var cur_d := w - pivot
			var s := clampf(cur_d.dot(orig_d) / maxf(1.0, orig_d.length_squared()), 0.02, 64.0)
			var trial := PackedVector2Array()
			for i in 4:
				trial.append(Vector2(maxf(0.0, pivot.x + (_drag_orig_piece.corners[i].x - pivot.x) * s), maxf(0.0, pivot.y + (_drag_orig_piece.corners[i].y - pivot.y) * s)))
			if GeometryMath.is_convex_quad(trial):
				pieces[selected_idx].corners = trial
				pieces[selected_idx].update_cache()
				piece_modified.emit()
		elif _drag_mode == DragMode.WARP and selected_idx >= 0:
			var d := w - _drag_start_world
			if mm.shift_pressed:
				if absf(d.x) >= absf(d.y): d.y = 0.0
				else: d.x = 0.0
			var trial := _drag_orig_piece.corners.duplicate()
			trial[_active_handle] = Vector2(maxf(0.0, trial[_active_handle].x + d.x), maxf(0.0, trial[_active_handle].y + d.y))
			if GeometryMath.is_convex_quad(trial):
				pieces[selected_idx].corners = trial
				pieces[selected_idx].update_cache()
				piece_modified.emit()
