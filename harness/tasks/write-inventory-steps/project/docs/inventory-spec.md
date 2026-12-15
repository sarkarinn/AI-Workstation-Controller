# Inventory

A fixed number of slots (`slot_count`, set in `_init(slots: int = 4)`). Each slot holds one item id (String) and a count, or is empty.

- `add(item: String, amount: int) -> int`: puts items in, stacking up to `MAX_STACK` (constant, 10) per slot. It fills existing stacks of the same item first (in slot order), then empty slots (in slot order). Returns how many items did NOT fit (0 if all fitted).
- `remove(item: String, amount: int) -> bool`: takes items out, from the last matching slot backwards. If there are fewer than `amount` in total, it removes nothing and returns false. Slots that reach 0 become empty.
- `count(item: String) -> int`: total of that item across all slots.
- `slot(i: int) -> Dictionary`: `{"item": String, "count": int}` for a filled slot, `{}` for an empty one.
- Emits `changed` (no arguments) once after every add or remove that changed something.
