extends Node2D
func _ready() -> void:
	var img = Image.new()
	for m in img.get_method_list():
		var n: String = str(m.name)
		if n.contains("png") or n.contains("load"):
			print("[m] " + n)
	get_tree().quit(0)
