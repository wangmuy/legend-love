extends Node

func _ready() -> void:
	var img := Image.load_from_file("res://engine-godot/verify_shots/09c_inn_walk2.png")
	img.convert(Image.FORMAT_RGBA8)
	# crop left strip region and upscale 3x for inspection
	var region := Rect2i(0, 240, 340, 200)
	var crop := img.get_region(region)
	crop.resize(region.size.x * 3, region.size.y * 3, Image.INTERPOLATE_NEAREST)
	crop.save_png("res://engine-godot/verify_shots/09c_strip_zoom.png")
	# bottom strip region
	var region2 := Rect2i(60, 480, 460, 200)
	var crop2 := img.get_region(region2)
	crop2.resize(region2.size.x * 2, region2.size.y * 2, Image.INTERPOLATE_NEAREST)
	crop2.save_png("res://engine-godot/verify_shots/09c_strip_zoom2.png")
	print("saved")
	get_tree().quit(0)
