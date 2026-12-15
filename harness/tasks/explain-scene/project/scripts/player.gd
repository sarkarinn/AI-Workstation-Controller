extends CharacterBody2D

signal coin_collected(value: int)

@onready var footsteps: AudioStreamPlayer2D = $FootstepSound
var coins := 0


func collect(value: int) -> void:
	coins += value
	coin_collected.emit(value)


func _physics_process(_delta: float) -> void:
	if velocity.length() > 10.0 and not footsteps.playing:
		footsteps.play()
	move_and_slide()
