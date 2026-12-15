extends SceneTree
# Step 1: count() and slot().

func fail(msg: String) -> void:
	print("FAIL: " + msg)
	quit(1)

func _init() -> void:
	var script = load("res://scripts/inventory.gd")
	if script == null or not script.can_instantiate():
		fail("scripts/inventory.gd is missing or does not load"); return
	var inv = script.new(3)
	inv._items[0] = {"item": "gem", "count": 4}
	inv._items[2] = {"item": "gem", "count": 6}
	inv._items[1] = {"item": "rope", "count": 2}
	if inv.count("gem") != 10: fail("count('gem') should be 10, got %d" % inv.count("gem")); return
	if inv.count("stone") != 0: fail("count('stone') should be 0"); return
	if inv.slot(1) != {"item": "rope", "count": 2}: fail("slot(1) should be {item: rope, count: 2}, got %s" % inv.slot(1)); return
	inv._items[1] = {}
	if inv.slot(1) != {}: fail("an empty slot should give {}, got %s" % inv.slot(1)); return
	var copy: Dictionary = inv.slot(0)
	if not copy.is_empty():
		copy["count"] = 99
	if inv.count("gem") != 10: fail("slot() must return a copy: changing it changed the inventory"); return
	print("PASS: step 1")
	quit(0)
