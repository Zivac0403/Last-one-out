extends Control
## Mini-igra BLEF
## Svi tajno odaberu broj. Tko se podudari s nekim, ispada.
## Ako se nitko ne podudari, raspon se prepolovi (1-100, 1-50, 1-25, 1-12, 1-6, 1-3, 1-2).
## Host je jedini sudac: samo on zna tuđe brojeve dok ih ne otkrije svima.
##
## Ulaz:  start(players)  -> zove SAMO host
## Izlaz: game_finished(results) -> emitira SAMO host
##        results = {"eliminated": [peer_id, ...], "survivors": [peer_id, ...]}

signal game_finished(results: Dictionary)

enum State { WAITING, PICKING, REVEAL, OVER }

# ---------------- PRAVILA (slobodno mijenjaj) ----------------
const RANGE_START := 100   # prva runda: brojevi 1..100
const RANGE_MIN := 2       # kad nitko ne ispadne, raspon se prepolovi, ali nikad ispod 1..2
const MAX_ROUNDS := 10     # nakon toliko rundi igra završi i ako nitko nije ispao
const PICK_TIME := 15.0    # sekundi za odabir; tko ne stigne, dobije nasumičan broj
const REVEAL_TIME := 4.0   # sekundi prikaza otkrivenih brojeva

# ---------------- SAMOSTALNI TEST (F6) ----------------
const TEST_BOT_COUNT := 4
const BOT_NAMES := ["Ana", "Marko", "Iva", "Luka", "Petra", "Ivan", "Sara"]

@onready var info_label: Label = %InfoLabel
@onready var timer_label: Label = %TimerLabel
@onready var players_list: VBoxContainer = %PlayersList
@onready var number_input: LineEdit = %NumberInput
@onready var selected_label: Label = %SelectedLabel
@onready var confirm_button: Button = %ConfirmButton
@onready var result_label: Label = %ResultLabel
@onready var restart_button: Button = %RestartButton

# --- Stanje koje imaju SVI (host ga šalje preko RPC-a) ---
var state: State = State.WAITING
var player_names: Dictionary = {}   # peer_id -> ime
var alive: Array = []               # tko je još u igri
var out: Array = []                 # tko je ispao
var picked: Array = []              # tko je već odabrao (samo id-evi, bez brojeva!)
var last_picks: Dictionary = {}     # peer_id -> broj, tek nakon otkrivanja
var round_number := 0
var range_max := RANGE_START
var time_left := 0.0

# --- Samo lokalno (moj ekran) ---
var _my_pick := 0
var _confirmed := false
var _test_mode := false

# --- Samo host ---
var _picks: Dictionary = {}         # peer_id -> broj (TAJNO, nikad se ne šalje prije otkrivanja)
var _bots: Array = []               # id-evi lažnih igrača u testu


func _ready() -> void:
	confirm_button.pressed.connect(_on_confirm_pressed)
	restart_button.pressed.connect(_on_restart_pressed)
	number_input.text_changed.connect(_on_number_input_changed)
	number_input.text_submitted.connect(_on_number_input_submitted)
	number_input.visible = false
	restart_button.visible = false
	confirm_button.disabled = true
	info_label.text = "Čekam početak igre..."
	timer_label.text = ""
	selected_label.text = ""
	result_label.text = ""

	var peer := multiplayer.multiplayer_peer
	if peer == null or peer is OfflineMultiplayerPeer:
		# Nema mreže -> scena je pokrenuta sama (F6). Igramo protiv botova.
		_test_mode = true
		if peer == null:
			multiplayer.multiplayer_peer = OfflineMultiplayerPeer.new()
		game_finished.connect(_on_test_game_finished)
		_start_test_game()
	else:
		# Prava mreža: javi hostu da je scena učitana, host onda zove start().
		var network := get_node_or_null("/root/Network")
		if network == null:
			push_error("Blef: nema Network autoloada.")
			return
		network.all_players_loaded.connect(_on_all_players_loaded)
		network.report_scene_loaded()


func _process(delta: float) -> void:
	if state != State.PICKING:
		return
	time_left = maxf(time_left - delta, 0.0)
	timer_label.text = "%d s" % ceili(time_left)
	if multiplayer.is_server() and time_left <= 0.0:
		_host_on_timeout()


# =============================================================
# ULAZ U IGRU (samo host)
# =============================================================

## new_players: peer_id -> {"name": String, ...}  (isti oblik kao Network.players)
func start(new_players: Dictionary) -> void:
	if not multiplayer.is_server():
		push_error("Blef: start() smije zvati samo host.")
		return
	var names := {}
	for id in new_players:
		names[id] = str(new_players[id].get("name", "Igrač %d" % id))
	_picks.clear()
	_setup.rpc(names)
	if alive.size() < 2:
		_host_finish()
		return
	_host_start_round(1, RANGE_START)


# =============================================================
# HOST LOGIKA
# =============================================================

func _host_start_round(new_round: int, new_range_max: int) -> void:
	_picks.clear()
	_round_started.rpc(new_round, new_range_max, alive)
	# Botovi (samo u testu) "razmišljaju" 1-4 sekunde pa odaberu.
	for bot_id in _bots:
		if bot_id in alive:
			var delay := randf_range(1.0, 4.0)
			get_tree().create_timer(delay).timeout.connect(_host_bot_pick.bind(bot_id, new_round))


func _host_bot_pick(bot_id: int, for_round: int) -> void:
	if state != State.PICKING or round_number != for_round:
		return
	_host_register_pick(bot_id, randi_range(1, range_max))


func _host_register_pick(id: int, number: int) -> void:
	if state != State.PICKING:
		return
	if not (id in alive) or _picks.has(id):
		return
	if number < 1 or number > range_max:
		return
	_picks[id] = number
	_pick_status.rpc(_picks.keys())
	if _picks.size() == alive.size():
		_host_resolve_round()


func _host_on_timeout() -> void:
	# Tko nije odabrao na vrijeme, dobije nasumičan broj.
	for id in alive:
		if not _picks.has(id):
			_picks[id] = randi_range(1, range_max)
	_host_resolve_round()


func _host_resolve_round() -> void:
	if state != State.PICKING:
		return
	state = State.REVEAL # odmah, da se runda ne riješi dvaput

	# Koliko puta se svaki broj pojavio?
	var counts := {}
	for id in _picks:
		var n: int = _picks[id]
		counts[n] = counts.get(n, 0) + 1

	# Tko ima broj koji je odabrao još netko?
	var matched: Array = []
	for id in _picks:
		if counts[_picks[id]] > 1:
			matched.append(id)

	var eliminated: Array = []
	var next_range := range_max
	var outcome := ""
	if matched.is_empty():
		outcome = "no_match"
		next_range = maxi(floori(range_max / 2.0), RANGE_MIN) # 100->50->25->12->6->3->2
	elif matched.size() == alive.size():
		outcome = "all_matched" # ne smiju ispasti svi -> runda se ponavlja
	else:
		outcome = "eliminated"
		eliminated = matched

	_reveal.rpc(_picks, eliminated, outcome, next_range)
	get_tree().create_timer(REVEAL_TIME).timeout.connect(
		_host_after_reveal.bind(eliminated.is_empty(), next_range))


func _host_after_reveal(nobody_out: bool, next_range: int) -> void:
	if state != State.REVEAL:
		return
	if not nobody_out or round_number >= MAX_ROUNDS:
		_host_finish()
	else:
		_host_start_round(round_number + 1, next_range)


func _host_finish() -> void:
	var results := {"eliminated": out.duplicate(), "survivors": alive.duplicate()}
	_game_over.rpc(results)
	game_finished.emit(results)


# =============================================================
# RPC: klijent -> host
# =============================================================

@rpc("any_peer", "call_local", "reliable")
func _request_pick(number: int) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		sender = multiplayer.get_unique_id()
	_host_register_pick(sender, number)


# =============================================================
# RPC: host -> svi (izvršava se i na hostu zbog call_local)
# =============================================================

@rpc("authority", "call_local", "reliable")
func _setup(names: Dictionary) -> void:
	player_names = names
	alive = names.keys()
	alive.sort()
	out.clear()
	picked.clear()
	last_picks.clear()
	round_number = 0
	range_max = RANGE_START
	restart_button.visible = false
	result_label.text = ""


@rpc("authority", "call_local", "reliable")
func _round_started(new_round: int, new_range_max: int, alive_ids: Array) -> void:
	state = State.PICKING
	round_number = new_round
	range_max = new_range_max
	alive = alive_ids.duplicate()
	picked.clear()
	last_picks.clear()
	_my_pick = 0
	_confirmed = false
	time_left = PICK_TIME
	result_label.text = ""
	_reset_number_input()
	_refresh_ui()


@rpc("authority", "call_local", "reliable")
func _pick_status(picked_ids: Array) -> void:
	picked = picked_ids
	_refresh_ui()


@rpc("authority", "call_local", "reliable")
func _reveal(all_picks: Dictionary, eliminated: Array, outcome: String, next_range: int) -> void:
	state = State.REVEAL
	last_picks = all_picks
	for id in eliminated:
		alive.erase(id)
		out.append(id)
	timer_label.text = ""

	match outcome:
		"no_match":
			if next_range < range_max:
				result_label.text = "Nitko se nije podudario!\nNovi raspon: 1-%d" % next_range
			else:
				result_label.text = "Nitko se nije podudario!\nRaspon je već najmanji."
		"all_matched":
			result_label.text = "Svi su se podudarili!\nNitko ne ispada, ponavljamo."
		"eliminated":
			result_label.text = "Ispada: %s" % _names_text(eliminated)
	_refresh_ui()


@rpc("authority", "call_local", "reliable")
func _game_over(results: Dictionary) -> void:
	state = State.OVER
	timer_label.text = ""
	number_input.visible = false
	var eliminated: Array = results.get("eliminated", [])
	if eliminated.is_empty():
		result_label.text = "KRAJ!\nNitko nije ispao."
	else:
		result_label.text = "KRAJ!\nIspali: %s" % _names_text(eliminated)
	restart_button.visible = _test_mode
	_refresh_ui()


# =============================================================
# UI (moj ekran)
# =============================================================

func _reset_number_input() -> void:
	number_input.text = ""
	number_input.placeholder_text = "1-%d" % range_max
	number_input.visible = true


func _on_number_input_changed(new_text: String) -> void:
	if not _can_pick():
		return
	var text := new_text.strip_edges()
	if text.is_valid_int() and int(text) >= 1 and int(text) <= range_max:
		_my_pick = int(text)
	else:
		_my_pick = 0
	_refresh_ui()


func _on_number_input_submitted(_text: String) -> void:
	_on_confirm_pressed()


func _on_confirm_pressed() -> void:
	if not _can_pick() or _my_pick == 0:
		return
	_confirmed = true
	number_input.release_focus() # zatvori tipkovnicu na mobitelu
	_request_pick.rpc_id(1, _my_pick) # zahtjev hostu
	_refresh_ui()


func _can_pick() -> bool:
	return state == State.PICKING and (multiplayer.get_unique_id() in alive) and not _confirmed


func _refresh_ui() -> void:
	if round_number > 0:
		info_label.text = "Runda %d   |   Brojevi 1-%d" % [round_number, range_max]

	# Popis igrača
	_clear_children(players_list)
	var ids := player_names.keys()
	ids.sort()
	for id in ids:
		var label := Label.new()
		label.add_theme_font_size_override("font_size", 30)
		label.text = "%s   %s" % [player_names[id], _status_text(id)]
		if id == multiplayer.get_unique_id():
			label.text += "   (ti)"
		players_list.add_child(label)

	# Polje za broj i Potvrdi
	var can_pick := _can_pick()
	number_input.editable = can_pick
	confirm_button.disabled = not can_pick or _my_pick == 0

	# Poruka ispod brojeva
	var me := multiplayer.get_unique_id()
	if me in out:
		selected_label.text = "Ispao si. Gledaš do kraja."
	elif state == State.PICKING:
		if _confirmed:
			selected_label.text = "Poslano: %d. Čekamo ostale..." % _my_pick
		elif _my_pick == 0:
			selected_label.text = "Odaberi broj od 1 do %d" % range_max
		else:
			selected_label.text = "Odabrano: %d  (stisni Potvrdi)" % _my_pick
	else:
		selected_label.text = ""


func _status_text(id: int) -> String:
	var number := ""
	if last_picks.has(id):
		number = "[%d]" % last_picks[id]
	if id in out:
		return "%s ISPAO" % number
	match state:
		State.PICKING:
			return "- odabrao" if id in picked else "- bira..."
		State.REVEAL, State.OVER:
			return number
	return ""


## Makne djecu odmah (ne tek na kraju framea), da stari redovi ne smetaju.
func _clear_children(container: Node) -> void:
	for child in container.get_children():
		container.remove_child(child)
		child.queue_free()


func _names_text(ids: Array) -> String:
	var names: PackedStringArray = []
	for id in ids:
		names.append(str(player_names.get(id, "?")))
	return ", ".join(names)


# =============================================================
# MREŽA (kad spojimo s glavnim dijelom)
# =============================================================

func _on_all_players_loaded() -> void:
	if multiplayer.is_server():
		var network := get_node("/root/Network")
		start(network.players)


# =============================================================
# SAMOSTALNI TEST (F6)
# =============================================================

func _start_test_game() -> void:
	var my_name: String = PlayerData.player_name
	if my_name.is_empty():
		my_name = "Ja"
	var test_players := {multiplayer.get_unique_id(): {"name": my_name}}
	_bots.clear()
	for i in TEST_BOT_COUNT:
		var bot_id := 100 + i
		test_players[bot_id] = {"name": "%s (bot)" % BOT_NAMES[i % BOT_NAMES.size()]}
		_bots.append(bot_id)
	start(test_players)


func _on_test_game_finished(results: Dictionary) -> void:
	print("BLEF gotov: ", results)


func _on_restart_pressed() -> void:
	_start_test_game()	
