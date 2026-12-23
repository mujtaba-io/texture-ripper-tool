class_name FilterPanel
extends PanelContainer

signal filters_changed
signal about_to_modify

var _target_stack: FilterStack = null
var _target_label: Label
var _list_box: VBoxContainer
var _add_btn: MenuButton

func _ready() -> void:
	custom_minimum_size = Vector2(260, 0)
	var root := VBoxContainer.new()
	root.add_theme_constant_override("separation", 6)
	add_child(root)

	var header := HBoxContainer.new()
	root.add_child(header)

	_target_label = Label.new()
	_target_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_target_label.text = "Filters: Entire Atlas"
	header.add_child(_target_label)

	_add_btn = MenuButton.new()
	_add_btn.text = "+ Add"
	_add_btn.flat = false
	var pop := _add_btn.get_popup()
	pop.add_item("Color Reduction (PS1)", FilterStack.FilterType.COLOR_REDUCE)
	pop.add_item("Brightness / Sat / Contrast", FilterStack.FilterType.BCS)
	pop.add_item("RGBA Channels", FilterStack.FilterType.RGBA)
	pop.add_item("Dithering (Bayer 4x4)", FilterStack.FilterType.DITHER)
	pop.add_item("Unsharp Mask (GIMP)", FilterStack.FilterType.UNSHARP_MASK)
	pop.id_pressed.connect(_on_add_filter)
	header.add_child(_add_btn)

	var sep := HSeparator.new()
	root.add_child(sep)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	root.add_child(scroll)

	_list_box = VBoxContainer.new()
	_list_box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_list_box.add_theme_constant_override("separation", 8)
	scroll.add_child(_list_box)

func set_target(stack: FilterStack, title: String) -> void:
	_target_stack = stack
	_target_label.text = title
	rebuild()

func _on_add_filter(id: int) -> void:
	if _target_stack == null:
		return
	about_to_modify.emit()
	_target_stack.add_filter(id as FilterStack.FilterType)
	rebuild()
	filters_changed.emit()

func rebuild() -> void:
	for child in _list_box.get_children():
		child.queue_free()
	if _target_stack == null or _target_stack.items.is_empty():
		var empty_lbl := Label.new()
		empty_lbl.text = "No modifiers applied.\nClick '+ Add' to stack filters."
		empty_lbl.modulate = Color(0.7, 0.7, 0.7)
		empty_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD
		_list_box.add_child(empty_lbl)
		return

	for i in _target_stack.items.size():
		var mod := _target_stack.items[i]
		_list_box.add_child(_build_modifier_card(i, mod))

func _build_modifier_card(idx: int, mod: FilterStack.FilterModifier) -> PanelContainer:
	var card := PanelContainer.new()
	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 4)
	card.add_child(vbox)

	# Title bar: Enable checkbox + Name + Remove button
	var top := HBoxContainer.new()
	vbox.add_child(top)

	var chk := CheckBox.new()
	chk.button_pressed = mod.enabled
	chk.text = mod.display_name()
	chk.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	chk.toggled.connect(func(on: bool):
		about_to_modify.emit()
		mod.enabled = on
		filters_changed.emit()
	)
	top.add_child(chk)

	var btn_del := Button.new()
	btn_del.text = "X"
	btn_del.custom_minimum_size = Vector2(26, 0)
	btn_del.pressed.connect(func():
		about_to_modify.emit()
		_target_stack.remove_at(idx)
		rebuild()
		filters_changed.emit()
	)
	top.add_child(btn_del)

	# Parameter sliders
	match mod.type:
		FilterStack.FilterType.COLOR_REDUCE:
			_add_slider(vbox, "Levels", 2.0, 64.0, 1.0, mod.params.x, func(v: float):
				mod.params.x = v; filters_changed.emit()
			)
		FilterStack.FilterType.BCS:
			_add_slider(vbox, "Bright", -1.0, 1.0, 0.02, mod.params.x, func(v: float):
				mod.params.x = v; filters_changed.emit()
			)
			_add_slider(vbox, "Contrast", 0.0, 3.0, 0.02, mod.params.y, func(v: float):
				mod.params.y = v; filters_changed.emit()
			)
			_add_slider(vbox, "Saturate", 0.0, 3.0, 0.02, mod.params.z, func(v: float):
				mod.params.z = v; filters_changed.emit()
			)
		FilterStack.FilterType.RGBA:
			_add_slider(vbox, "Red", 0.0, 2.0, 0.02, mod.params.x, func(v: float):
				mod.params.x = v; filters_changed.emit()
			)
			_add_slider(vbox, "Green", 0.0, 2.0, 0.02, mod.params.y, func(v: float):
				mod.params.y = v; filters_changed.emit()
			)
			_add_slider(vbox, "Blue", 0.0, 2.0, 0.02, mod.params.z, func(v: float):
				mod.params.z = v; filters_changed.emit()
			)
			_add_slider(vbox, "Alpha", 0.0, 2.0, 0.02, mod.params.w, func(v: float):
				mod.params.w = v; filters_changed.emit()
			)
		FilterStack.FilterType.DITHER:
			_add_slider(vbox, "Strength", 0.0, 1.0, 0.02, mod.params.x, func(v: float):
				mod.params.x = v; filters_changed.emit()
			)
			_add_slider(vbox, "Levels", 2.0, 64.0, 1.0, mod.params.y, func(v: float):
				mod.params.y = v; filters_changed.emit()
			)
			_add_slider(vbox, "Px Scale", 1.0, 4.0, 1.0, mod.params.z, func(v: float):
				mod.params.z = v; filters_changed.emit()
			)
		FilterStack.FilterType.UNSHARP_MASK:
			_add_slider(vbox, "Radius", 0.2, 10.0, 0.1, mod.params.x, func(v: float):
				mod.params.x = v; filters_changed.emit()
			)
			_add_slider(vbox, "Amount", 0.0, 5.0, 0.05, mod.params.y, func(v: float):
				mod.params.y = v; filters_changed.emit()
			)
			_add_slider(vbox, "Threshold", 0.0, 1.0, 0.01, mod.params.z, func(v: float):
				mod.params.z = v; filters_changed.emit()
			)

	return card

func _add_slider(parent: VBoxContainer, label_text: String, min_v: float, max_v: float, step: float, init_v: float, on_change: Callable) -> void:
	var row := HBoxContainer.new()
	parent.add_child(row)

	var lbl := Label.new()
	lbl.text = label_text
	lbl.custom_minimum_size = Vector2(68, 0)
	row.add_child(lbl)

	var slider := HSlider.new()
	slider.min_value = min_v
	slider.max_value = max_v
	slider.step = step
	slider.value = init_v
	slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(slider)

	var val_lbl := Label.new()
	val_lbl.custom_minimum_size = Vector2(36, 0)
	val_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	val_lbl.text = "%.0f" % init_v if step >= 1.0 else "%.2f" % init_v
	row.add_child(val_lbl)

	slider.value_changed.connect(func(v: float):
		val_lbl.text = "%.0f" % v if step >= 1.0 else "%.2f" % v
		on_change.call(v)
	)
