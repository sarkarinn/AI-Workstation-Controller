extends CanvasLayer

@onready var score_label: Label = $ScoreLabel
@onready var pickup_sound: AudioStreamPlayer = $PickupSound
var score := 0


func _ready() -> void:
	var player := get_node("../Player")
	player.coin_collected.connect(_on_coin_collected)


func _on_coin_collected(value: int) -> void:
	score += value
	score_label.text = "Score: %d" % score
	pickup_sound.play()
