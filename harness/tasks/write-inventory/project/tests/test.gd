extends SceneTree

func _init() -> void:
	var script = load("res://scripts/inventory.gd")
	if script == null or not script.can_instantiate():
		print("FAIL: scripts/inventory.gd is missing or does not load")
		quit(1)
		return
	var inv = script.new(2)
	var left: int = inv.add("arrow", 15)
	if left != 0 or inv.count("arrow") != 15:
		print("FAIL: add 15 arrows into 2 slots should fit (left %d, count %d)" % [left, inv.count("arrow")])
		quit(1)
		return
	if inv.slot(0) != {"item": "arrow", "count": 10}:
		print("FAIL: slot 0 should hold 10 arrows, got %s" % inv.slot(0))
		quit(1)
		return
	print("PASS: basic stacking")
	quit(0)
