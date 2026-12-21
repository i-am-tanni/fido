package game
import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"

CRLF :: "\r\n"


MSG_TEMPLATE :: [Ev_Type]Msg_Template {
	.Ev_Npc_Ignore = {},
	.Ev_Say = {actor = "You say, \"$T\"", witness = "$N says, \"$T\""},
	.Ev_Open_Door = {actor = "You open $n.", witness = "$N opens $n."},
	.Ev_Close_Door = {actor = "You close $n.", witness = "$N closes $n."},
	.Ev_Get = {actor = "You get $n.", witness = "$N gets $n."},
	.Ev_Drop = {actor = "You drop $n.", witness = "$N drops $n."},
	.Ev_Depart = {actor = "You leave $T.", witness = "$N departs $T."},
	.Ev_Arrive = {witness = "$N arrives from the $T."},
}

direction_to_string := [Direction]string {
	.Dir_None  = "Nowhere",
	.Dir_North = "North",
	.Dir_South = "South",
	.Dir_East  = "East",
	.Dir_West  = "West",
}

direction_to_string_downcase := [Direction]string {
	.Dir_None  = "nowhere",
	.Dir_North = "north",
	.Dir_South = "south",
	.Dir_East  = "east",
	.Dir_West  = "west",
}

Msg_Payload :: struct {
	actor_name:        string,
	actor_he:          string,
	actor_his:         string,
	actor_him:         string,
	actor_himself:     string,
	victim_name:       string,
	victim_he:         string,
	victim_his:        string,
	victim_him:        string,
	victim_himself:    string,
	object_name:       string,
	text_substitution: string,
}

Msg_Template :: struct {
	actor:   string,
	victim:  string,
	witness: string,
}

try_look :: proc(g_mem: ^GameMem, event: Request) -> bool {
	self_id := deref(g_mem, event.actor) or_return
	room_id := deref(g_mem, g_mem.parent[self_id]) or_return
	// output to connection if available
	if conn_pool, i, has_conn := soa_pool_get(&g_mem.player, self_id); has_conn {
		sb := string_builder(4096) or_return
		room_show := prop_get(&g_mem.show, room_id) or_return
		contents := prop_get(&g_mem.hierarchy, room_id) or_return
		exits, _ := prop_get(&g_mem.exit, room_id)
		write_ln(&sb, room_show.name)
		write_ln(&sb, room_show.long)
		write_exits(&sb, g_mem, exits, self_id)
		write_children(&sb, g_mem, contents, self_id)
		write_prompt(&sb, g_mem, self_id)
		output1(strings.to_string(sb), conn_pool[i].conn_ref)
		return true
	}
	return true
}

try_look_at :: proc(g_mem: ^GameMem, event: Request) -> bool {
	self_id := deref(g_mem, event.actor) or_return
	room_id := deref(g_mem, g_mem.parent[self_id]) or_return
	contents := prop_get(&g_mem.hierarchy, room_id) or_return
	_, show, found := find_1(contents, event.args)
	// output to connection if available
	if conn_pool, i, has_conn := soa_pool_get(&g_mem.player, self_id); has_conn {
		sb := string_builder(4096) or_return
		write_ln(&sb, show.name)
		write_ln(&sb, show.long)
		write_prompt(&sb, g_mem, self_id)
		output1(strings.to_string(sb), conn_pool[i].conn_ref)
		return true
	}
	return true
}

try_move :: proc(g_mem: ^GameMem, event: Request) -> bool {
	self_id := deref(g_mem, event.actor) or_return
	room_id := deref(g_mem, g_mem.parent[self_id]) or_return
	exits := prop_get(&g_mem.exit, room_id) or_return
	depart_exit := exit_get(exits, event.exit_keyword) or_return
	to_room_id := deref(g_mem, depart_exit.to_ref) or_return
	depart_room_contents := prop_get(&g_mem.hierarchy, room_id) or_return
	arrive_room_contents := prop_get(&g_mem.hierarchy, to_room_id) or_return
	arrive_exits := prop_get(&g_mem.exit, to_room_id) or_return
	arrive_exit, found := exit_reverse_lookup(arrive_exits, depart_exit.to_ref)
	arrive_direction := found ? arrive_exit.direction : .Dir_None
	act(
		g_mem,
		Event {
			type = .Ev_Depart,
			actor = self_id,
			text = direction_to_string_downcase[depart_exit.direction],
		},
		depart_room_contents,
		MSG_TEMPLATE[.Ev_Depart],
		prompt = false,
	)
	act(
		g_mem,
		Event {
			type = .Ev_Arrive,
			actor = self_id,
			text = direction_to_string_downcase[arrive_direction],
		},
		arrive_room_contents,
		MSG_TEMPLATE[.Ev_Arrive],
		prompt = false,
	)
	child_move(g_mem, event.actor, depart_exit.to_ref) or_return
	try_look(
		g_mem,
		Request{type = .Rq_Look, actor = event.actor, room = depart_exit.to_ref},
	) or_return
	return true
}

try_open :: proc(g_mem: ^GameMem, event: Request) -> bool {
	self_id := deref(g_mem, event.actor) or_return
	room_id := deref(g_mem, g_mem.parent[self_id]) or_return
	if event.exit_keyword != .Dir_None && try_open_door(g_mem, event, self_id, room_id) {
		return true
	}
	return true
}

try_open_door :: proc(g_mem: ^GameMem, event: Request, self_id: Id, room_id: Id) -> bool {
	exits := prop_get(&g_mem.exit, room_id) or_return
	exit := exit_get(exits, event.exit_keyword) or_return
	door_id := deref_or_zero(g_mem, &exit.door) or_return
	access := flag_set_get(g_mem.access, door_id) or_return
	if .Is_Door not_in access do return false
	door := prop_get(&g_mem.show, door_id) or_return
	if .Is_Open in access {
		err_act(g_mem, .Err_Already_Open, self_id, door_id)
		return true
	}
	if exit.blocked_by != {} {
		// TODO
	}
	actor := prop_get(&g_mem.show, self_id) or_return
	access += {.Is_Open}
	room_contents := prop_get(&g_mem.hierarchy, room_id) or_return
	return act(
		g_mem,
		Event{type = .Ev_Open_Door, actor = self_id, target = door_id},
		room_contents,
		MSG_TEMPLATE[.Ev_Open_Door],
	)
}

try_close_door :: proc(g_mem: ^GameMem, event: Request, self_id: Id, room_id: Id) -> bool {
	// confirm all data is available before state change
	exits := prop_get(&g_mem.exit, room_id) or_return
	exit := exit_get(exits, event.exit_keyword) or_return
	door_id := deref_or_zero(g_mem, &exit.door) or_return
	access := flag_set_get(g_mem.access, door_id) or_return
	if .Is_Door not_in access do return false
	door := prop_get(&g_mem.show, door_id) or_return
	sb := string_builder(128) or_return
	if .Is_Open not_in access {
		err_act(g_mem, .Err_Already_Closed, self_id, door_id)
		return true
	}
	if exit.blocked_by != {} {
		// TODO
	}
	access -= {.Is_Open}
	room_contents := prop_get(&g_mem.hierarchy, room_id) or_return
	act(
		g_mem,
		Event{type = .Ev_Close_Door, actor = self_id, target = door_id},
		room_contents,
		MSG_TEMPLATE[.Ev_Close_Door],
	)
	return true
}

try_chat :: #force_inline proc(g_mem: ^GameMem, event: NetworkEvent, msg: string) -> bool {
	return publish(g_mem, .Ch_General, event.game_ref, msg)
}

publish :: proc(g_mem: ^GameMem, topic: Ch_Topic, ref: Ref, msg: string) -> bool {
	self_id := deref(g_mem, ref) or_return
	entity := prop_get(&g_mem.entity, self_id) or_return
	if topic not_in entity.subscriptions {
		output1_via_ref(g_mem, ref, "You are not subscribed to that channel.\r\n")
		return true
	}
	show := prop_get(&g_mem.show, self_id) or_return
	chat_msg := fmt.tprintf("{0}: {1}{2}", show.name, msg, CRLF)
	output_n(chat_msg, g_mem.channel[topic][:])
	return true
}

try_say :: proc(g_mem: ^GameMem, event: Request) -> bool {
	self_id := deref(g_mem, event.actor) or_return
	room_contents := room_contents(g_mem, event.room) or_return
	return act(
		g_mem,
		Event{type = .Ev_Say, actor = self_id, text = event.args},
		room_contents,
		template = MSG_TEMPLATE[.Ev_Say],
		prompt = false,
	)
}

try_get :: proc(g_mem: ^GameMem, event: Request) -> bool {
	self_id := deref(g_mem, event.actor) or_return
	room_id := deref(g_mem, event.room) or_return
	room_contents := prop_get(&g_mem.hierarchy, room_id) or_return
	anatomy := prop_get(&g_mem.anatomy, self_id) or_return
	item_id, _ := find_1(room_contents, event.args, self_id, {.Portable}) or_return
	slot := empty_carry_slot_get(anatomy.eq_slots[:]) or_return
	item_ref := ref_get(g_mem, item_id) or_return
	child_move(g_mem, item_ref, event.actor)
	slot.equipped = item_ref
	act(
		g_mem,
		Event{type = .Ev_Get, actor = self_id, target = item_id},
		room_contents,
		MSG_TEMPLATE[.Ev_Get],
	)
	return true
}

try_drop :: proc(g_mem: ^GameMem, event: Request) -> bool {
	self_id := deref(g_mem, event.actor) or_return
	room_id := deref(g_mem, event.room) or_return
	room_contents := prop_get(&g_mem.hierarchy, room_id) or_return
	self_contents := prop_get(&g_mem.hierarchy, self_id) or_return
	anatomy := prop_get(&g_mem.anatomy, self_id) or_return
	item_id, _ := find_1(self_contents, event.args) or_return
	item_ref := ref_get(g_mem, item_id) or_return
	child_move(g_mem, item_ref, event.room)
	for &slot in anatomy.eq_slots {
		if slot.equipped == item_ref {
			slot.equipped = {}
			break
		}
	}
	act(
		g_mem,
		Event{type = .Ev_Drop, actor = self_id, target = item_id},
		room_contents,
		MSG_TEMPLATE[.Ev_Drop],
	)
	return true
}

inventory :: proc(g_mem: ^GameMem, event: Request) -> bool {
	self_id := deref(g_mem, event.actor) or_return
	anatomy := prop_get(&g_mem.anatomy, self_id) or_return
	if conn_pool, i, has_conn := soa_pool_get(&g_mem.player, self_id); has_conn {
		sb := string_builder(1024) or_return
		for &slot in anatomy.eq_slots {
			write_string(&sb, eq_slot_loc_to_string(slot.type))
			if slot.equipped == {} {
				write_ln(&sb, ": empty")
				continue
			}
			item_id := deref(g_mem, slot.equipped) or_return
			show := prop_get(&g_mem.show, item_id) or_continue
			sbprintfcrlf(&sb, ": %s", show.name)
		}
		write_prompt(&sb, g_mem, self_id)
		output1(strings.to_string(sb), conn_pool[i].conn_ref)
	}
	return true
}

eq_slot_loc_to_string :: proc(loc: Eq_Slot_Loc) -> string {
	switch loc {
	case .Eq_Main_Hand:
		return "Main Hand"
	}
	return "err"
}

send_to_room :: proc(msg: string, room_contents: ^Hierarchy, except: []Id) {
	players := make([dynamic]ConnRef, context.temp_allocator)
	it := to_child_iter(room_contents.first_kid)
	for child in next_child(&it) {
		if slice.contains(except, child) do continue
		if conn_pool, i, has_conn := soa_pool_get(&g_mem.player, child); has_conn {
			append(&players, conn_pool[i].conn_ref)
		}
	}
	output_n(msg, players[:])
}

send_to_room_and_prompt :: proc(
	sb: ^strings.Builder,
	msg_to_send_to_everyone: string,
	room_contents: ^Hierarchy,
	except: []Id,
) {
	conns := make([dynamic]ConnRef, context.temp_allocator)
	ids := make([dynamic]Id, context.temp_allocator)
	it := to_child_iter(room_contents.first_kid)
	for child in next_child(&it) {
		if slice.contains(except, child) do continue
		if conn_pool, i, has_conn := soa_pool_get(&g_mem.player, child); has_conn {
			append(&conns, conn_pool[i].conn_ref)
			append(&ids, child)
		}
	}

	output_n(msg_to_send_to_everyone, conns[:])

	for id, i in ids {
		strings.builder_reset(sb)
		write_prompt(sb, g_mem, id)
		output1(strings.to_string(sb^), conns[i])
	}
}


empty_carry_slot_get :: proc(slots: []Eq_Slot) -> (^Eq_Slot, bool) {
	for &slot in slots {
		// if the slot can pick up an item and is currently empty
		if .Eq_Can_Carry in slot.flags && slot.equipped == {} {
			return &slot, true
		}
	}
	return nil, false
}

find_1 :: proc(
	room: ^Hierarchy,
	keywords: string,
	skip_id := Id(0),
	filter: bit_set[Property] = {},
	ordinal := 0,
) -> (
	id: Id,
	show: ^Show,
	ok: bool,
) {
	keyword_ids: [4]u16
	assert(ordinal >= 0)
	ordinal := ordinal
	terms := string_to_kw_ids(&g_mem.keyword, keywords, keyword_ids[:]) or_return
	it := to_child_iter(room.first_kid)
	for child in next_child(&it) {
		if !has_properties(g_mem, child, filter) || child == skip_id {
			continue
		}
		child_show, show_ok := prop_get(&g_mem.show, child)
		if !show_ok || !keyword_match(terms, child_show.keyword[:]) {
			continue
		}
		// skip keyword matches until the desired ordinal is reached
		if ordinal > 0 {
			ordinal -= 1
			continue
		}
		return child, child_show, true
	}
	// not found!
	return
}

find_n :: proc(
	room: ^Hierarchy,
	keywords: string,
	skip_ids: []Id = {Id(0)},
	filter: bit_set[Property] = {},
	quantity := 1,
	allocator := context.temp_allocator,
) -> (
	[]Id,
	[]^Show,
	bool,
) {
	keyword_ids: [4]u16
	assert(quantity > 0)
	found := make([dynamic]Id, quantity, allocator)
	show_list := make([dynamic]^Show, quantity, allocator)
	quantity := quantity
	terms, is_ok := string_to_kw_ids(&g_mem.keyword, keywords, keyword_ids[:])
	if !is_ok do return {}, {}, false
	it := to_child_iter(room.first_kid)
	for child in next_child(&it) {
		// skip keyword matches until the desired ordinal is reached
		if quantity <= 0 {
			break
		}
		if !has_properties(g_mem, child, filter) || slice.contains(skip_ids, child) {
			continue
		}
		child_show, show_ok := prop_get(&g_mem.show, child)
		if !show_ok || !keyword_match(terms, child_show.keyword[:]) {
			continue
		}
		append(&found, child)
		append(&show_list, child_show)
		quantity -= 1
	}
	return found[:], show_list[:], len(found) > 0
}

write_exits :: proc(sb: ^strings.Builder, g_mem: ^GameMem, exits: ^Exitable, observer: Id) {
	exit_clean_up := false
	strings.write_string(sb, "Obvious Exits: [")

	// skip salient index
	first := true
	for &exit, i in exits.exit_list_sorted[1:] {
		// exclude and clean up exits with bad references
		if !is_ref_ok(g_mem, exit.to_ref) {
			exit.is_deleted = true
			exit_clean_up = true
			continue
		}
		// write comma separated
		if !first {
			strings.write_string(sb, ", ")
		}
		first := false
		strings.write_string(sb, direction_to_string[exit.direction])
	}
	write_ln(sb, "]")

	if exit_clean_up {
		// again, skip salient index
		for &exit in exits.exit_list_sorted[1:] {
			if exit.is_deleted {
				exit_rmv(exits, exit.direction)
			}
		}
	}
}

write_children :: proc(sb: ^strings.Builder, g_mem: ^GameMem, contents: ^Hierarchy, observer: Id) {
	clean_up_list := make([dynamic]Id, context.temp_allocator)
	it := to_child_iter(contents.first_kid, observer)
	for child in next_child(&it) {
		child_show := prop_get(&g_mem.show, child) or_continue
		if child_show.is_hidden {
			continue
		}
		strings.write_string(sb, "  ")
		write_ln(sb, child_show.short)
	}
}

write_prompt :: proc(sb: ^strings.Builder, g_mem: ^GameMem, _self_id: Id) {
	write_string(sb, "> ")
}

write_string :: proc(sb: ^strings.Builder, s: string) -> int {
	bytes: int
	for b in transmute([]byte)s {
		// ignore any carriage returns
		if b == '\r' {
			continue
		}
		// ..and expand any newlines
		if b == '\n' {
			bytes += strings.write_string(sb, CRLF)
			continue
		}

		bytes += strings.write_byte(sb, b)
	}
	return bytes
}

write_ln :: proc(sb: ^strings.Builder, s: string) -> int {
	bytes := write_string(sb, s)
	bytes += strings.write_string(sb, CRLF)
	return bytes
}

string_builder :: #force_inline proc(
	bytes: int,
	allocator := context.temp_allocator,
) -> (
	strings.Builder,
	bool,
) {
	sb, err := strings.builder_make_len_cap(0, bytes, allocator)
	return sb, err == nil
}

CUSHION :: 256 // bytes reserved for names and prompt
MAX_MSG_SIZE :: 4096
// notify members of the room an event has occured and also handle messages for connections
act :: proc(
	g_mem: ^GameMem,
	ev: Event,
	contents: ^Hierarchy,
	template: Msg_Template,
	prompt := true,
) -> bool {
	substitutions := payload(g_mem, ev) or_return
	size := min(MAX_MSG_SIZE, len(template.witness) + len(ev.text) + CUSHION)
	sb := string_builder(size) or_return
	witness_conn_pool := make([dynamic]ConnRef, context.temp_allocator)
	witness_id_pool := make([dynamic]Id, context.temp_allocator)
	it := to_child_iter(contents.first_kid)
	for child in next_child(&it) {
		conn_pool, i, has_conn := soa_pool_get(&g_mem.player, child)
		if !has_conn && ev.type != .Ev_Npc_Ignore {
			// TODO dispatch event to npc
			continue
		}
		if child == ev.actor {
			expand_tokens(&sb, template.actor, substitutions) or_return
			if prompt {
				write_prompt(&sb, g_mem, child)
			}
			output1(strings.to_string(sb), conn_pool[i].conn_ref)
			strings.builder_reset(&sb)
			continue
		}
		if child == ev.target {
			expand_tokens(&sb, template.victim, substitutions) or_return
			if prompt {
				write_prompt(&sb, g_mem, child)
			}
			output1(strings.to_string(sb), conn_pool[i].conn_ref)
			strings.builder_reset(&sb)
			continue
		}
		append(&witness_conn_pool, conn_pool[i].conn_ref)
		append(&witness_id_pool, child)
	}


	if len(witness_conn_pool) == 0 {
		// no witnesses!
		return true
	}

	expand_tokens(&sb, template.witness, substitutions) or_return
	output_n(strings.to_string(sb), witness_conn_pool[:])

	if !prompt {
		return true
	}
	for witness, i in witness_id_pool {
		strings.builder_reset(&sb)
		write_prompt(&sb, g_mem, witness)
		output1(strings.to_string(sb), witness_conn_pool[i])
	}

	return true
}

payload :: proc(g_mem: ^GameMem, ev: Event) -> (payload: Msg_Payload, ok: bool) {
	show: ^Show
	has_show: bool
	show = prop_get(&g_mem.show, ev.actor) or_return
	payload.actor_name = show.name
	if ev.target != INVALID_INDEX {
		show := prop_get(&g_mem.show, ev.target) or_return
		payload.victim_name = show.name
	}
	if ev.object != INVALID_INDEX {
		show := prop_get(&g_mem.show, ev.object) or_return
		payload.object_name = show.name
	}
	if len(ev.text) > 0 {
		payload.text_substitution = ev.text
	}
	ok = true
	return
}

// Legend:
//    $N = actor name
//    $E = actor he
//    $M = actor him
//    $S = actor his
// $SELF = actor himself
//    $n = target name
//    $e = target he
//    $m = target him
//    $s = target his
// $self = target himself
//    $o = object name
//    $$ = '$' character
//    $T = text substitution
//
expand_tokens :: proc(
	sb: ^strings.Builder,
	template: string,
	payload: Msg_Payload,
	allocator := context.temp_allocator,
) -> bool {
	i := 0
	n := len(template)
	for i < n {
		if template[i] == '\r' {
			i += 1
			continue
		}
		if template[i] == '\n' {
			strings.write_string(sb, CRLF)
			i += 1
			continue
		}
		if ch := template[i]; ch != '$' {
			strings.write_byte(sb, ch)
			i += 1
			continue
		}
		// invalid if the template ends with '$'
		assert(i + 1 < n)

		// if character is '$' and i < len(template)
		switch template[i + 1] {
		// ..and the next character is..
		case 'N':
			strings.write_string(sb, payload.actor_name)
		case 'E':
			strings.write_string(sb, payload.actor_he)
		case 'M':
			if strings.has_prefix(template[i:], "$MSELF") {
				strings.write_string(sb, payload.actor_himself)
				i += 6
				continue
			}
			strings.write_string(sb, payload.actor_him)

		case 'S':
			strings.write_string(sb, payload.actor_his)
		case 'n':
			strings.write_string(sb, payload.victim_name)
		case 'e':
			strings.write_string(sb, payload.victim_he)
		case 'm':
			if strings.has_prefix(template[i:], "$mself") {
				strings.write_string(sb, payload.victim_himself)
				i += 6
				continue
			}
			strings.write_string(sb, payload.victim_him)

		case 's':
			strings.write_string(sb, payload.victim_his)
		case 'o':
			strings.write_string(sb, payload.object_name)
		case 'T':
			strings.write_string(sb, payload.text_substitution)
		case:
		// invalid? do nothing
		}
		i += 2
	}

	strings.write_string(sb, CRLF)
	return true
}

sbprintfcrlf :: proc(buf: ^strings.Builder, format: string, args: ..any) {
	fmt.sbprintf(buf, format, ..args)
	strings.write_string(buf, "\r\n")
}

room_contents :: proc(g_mem: ^GameMem, room_ref: Ref) -> (data: ^Hierarchy, ok: bool) {
	room_id := deref(g_mem, room_ref) or_return
	return prop_get(&g_mem.hierarchy, room_id)
}

err_act :: proc(g_mem: ^GameMem, type: Err_Act_Type, self_id: Id, target_id: Id) {
	if conn_pool, i, has_conn := soa_pool_get(&g_mem.player, self_id); has_conn {
		conn := conn_pool[i].conn_ref
		sb, ok := string_builder(128)
		assert(ok)
		msg: string
		switch type {
		case .Err_Already_Open:
			msg := "It's already open."
		case .Err_Already_Closed:
			msg := "It's already closed."
		}
		write_ln(&sb, msg)
		write_prompt(&sb, g_mem, self_id)
		output1(strings.to_string(sb), conn)
		return
	}
	// TODO ..else dispatch_err(type, actor_id, target_id) to npc
	return
}
