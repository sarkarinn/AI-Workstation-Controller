extends SceneTree
# Step 2: add().

var changes := 0

func _on_changed() -> void:
	changes += 1

func fail(msg: String) -> void:
	print("FAIL: " + msg)
	quit(1)

func _init() -> void:
	var script = load("res://scripts/inventory.gd")
	if script == null or not script.can_instantiate():
		fail("scripts/inventory.gd is missing or does not load"); return
	var inv = script.new(2)
	inv.changed.connect(_on_changed)
	if inv.add("arrow", 15) != 0: fail("add 15 arrows into 2 empty slots should return 0"); return
	if inv.slot(0) != {"item": "arrow", "count": 10}: fail("slot 0 should hold 10 arrows, got %s" % inv.slot(0)); return
	if inv.slot(1) != {"item": "arrow", "count": 5}: fail("slot 1 should hold 5 arrows, got %s" % inv.slot(1)); return
	if inv.add("arrow", 8) != 3: fail("adding 8 more arrows: 5 fit in slot 1, so 3 should be returned"); return
	if changes != 2: fail("changed should have fired twice (once per add that changed something), got %d" % changes); return
	if inv.add("bolt", 1) != 1: fail("a full inventory should return all of a new item"); return
	if changes != 2: fail("an add that changes nothing must not emit changed"); return
	print("PASS: step 2")
	quit(0)
