extends SceneTree
# Step 3: remove().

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
	var inv = script.new(3)
	inv._items[0] = {"item": "coin", "count": 10}
	inv._items[1] = {"item": "key", "count": 1}
	inv._items[2] = {"item": "coin", "count": 3}
	inv.changed.connect(_on_changed)
	if inv.remove("coin", 20): fail("removing 20 coins when there are 13 must return false"); return
	if inv.count("coin") != 13 or changes != 0: fail("a failed remove must change nothing and not emit changed"); return
	if not inv.remove("coin", 5): fail("removing 5 coins should return true"); return
	if inv.slot(2) != {}: fail("the last coin slot should be emptied first and become {}, got %s" % inv.slot(2)); return
	if inv.slot(0) != {"item": "coin", "count": 8}: fail("slot 0 should have 8 coins left, got %s" % inv.slot(0)); return
	if inv.slot(1) != {"item": "key", "count": 1}: fail("the key must not be touched"); return
	if changes != 1: fail("changed should fire once per successful remove, got %d" % changes); return
	print("PASS: step 3")
	quit(0)
