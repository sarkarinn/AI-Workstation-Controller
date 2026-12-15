extends RefCounted
class_name Inventory
## See docs/inventory-spec.md. The storage and _init are done; fill in the four functions below.

signal changed

const MAX_STACK := 10
var slot_count: int
## One entry per slot: {} when empty, or {"item": String, "count": int}.
var _items: Array = []


func _init(slots: int = 4) -> void:
	slot_count = slots
	for i in slots:
		_items.append({})


## Total of `item` across all slots.
func count(item: String) -> int:
	return 0


## A copy of slot i: {"item": ..., "count": ...}, or {} when empty.
func slot(i: int) -> Dictionary:
	return {}


## Fill existing stacks of `item` first (slot order, up to MAX_STACK), then empty slots (slot order).
## Return how many did not fit. Emit `changed` once if anything was added.
func add(item: String, amount: int) -> int:
	return amount


## If fewer than `amount` in total: change nothing, return false.
## Otherwise take from the last matching slot backwards; a slot that reaches 0 becomes {}.
## Emit `changed` once and return true.
func remove(item: String, amount: int) -> bool:
	return false
