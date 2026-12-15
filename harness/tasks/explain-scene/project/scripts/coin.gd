extends Area2D

@export var value := 1


func _ready() -> void:
	body_entered.connect(_on_body_entered)


func _on_body_entered(body: Node) -> void:
	if body.has_method("collect"):
		body.collect(value)
		queue_free()
