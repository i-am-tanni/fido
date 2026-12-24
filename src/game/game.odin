package game

import "../shared"
import "base:runtime"
import "core:container/queue"
import "core:fmt"
import "core:nbio"
import "core:slice"
import "core:strings"
import "core:sync/chan"

///
/// Shared types
///

Ref :: shared.Ref
ConnRef :: shared.ConnRef
Id :: shared.Id
BLOCK_IN_SIZE :: shared.BLOCK_IN_SIZE
BLOCK_OUT_SIZE :: shared.BLOCK_OUT_SIZE
NetworkEvent :: shared.NetworkEvent
UserOutput :: shared.UserOutput
NetworkEventType :: shared.NetworkEventType

///
/// Constants
///

MAX_DIR_VAL :: int(max(Direction))
MAX_ENTITY_ID :: 24
INVALID_INDEX :: 0

MAX_CH_SUBSCRIBERS :: 256
SPAWN_ROOM :: Ref{1, 0}

///
/// Globals
///

g_mem: ^GameMem
input_channel: chan.Chan(NetworkEvent)
// channel for obtaining recycled input blocks that back NetworkEvents
blocks_in: chan.Chan(^[BLOCK_IN_SIZE]byte)
// channel for obtaining recycled output blocks that back UserOutput
blocks_out: chan.Chan(^[BLOCK_OUT_SIZE]byte)
output_channel: chan.Chan(UserOutput)

///
/// Types
///

Property :: enum {
	None,
	Hierarchy,
	Show,
	Health,
	Exitable,
	Player,
	Portable,
	Anatomy,
	Access,
	Link,
}

PropertyData :: union {
	Hierarchy,
	Show,
	Health,
	Exitable,
	Player,
	Portable,
	Anatomy,
	Access,
	Link,
}

// chat and notification channels
Ch_Topic :: enum {
	Ch_General,
}

Entity :: struct {
	ref:           Ref,
	property_set:  bit_set[Property],
	subscriptions: bit_set[Ch_Topic],
}

Direction :: enum {
	Dir_None,
	Dir_North,
	Dir_South,
	Dir_East,
	Dir_West,
}

ExitData :: struct {
	to_ref:     Ref,
	blocked_by: Ref,
	door:       Ref,
	direction:  Direction,
	// flag for clean up
	is_deleted: bool,
}


// A cyclical double-linked list for nesting entities
// built on top of an array
Hierarchy :: struct {
	ref:       Ref,
	first_kid: ^Hierarchy,
	next_sib:  ^Hierarchy,
	prev_sib:  ^Hierarchy,
}

Show :: struct {
	keyword:   [dynamic; 8]u16,
	name:      string,
	short:     string,
	long:      string,
	// do not show in list of items in the room
	is_hidden: bool,
}

Health :: struct {
	hp:            i32,
	hp_max:        i32,
	hp_regen_rate: i32,
}

Exitable :: struct {
	exit_list_sorted: [dynamic; 8]ExitData,
	sparse:           [Direction]u8,
}

// a player controlled entity
Player :: struct {
	conn_ref: ConnRef,
}

// a property of something that can be carried in inventory or put in a container
Portable :: bit_set[Portable_Flag]

Portable_Flag :: enum {
	Has_Portable,
}

Eq_Flag :: enum {
	Eq_Can_Carry,
}

Eq_Slot_Loc :: enum {
	Eq_Main_Hand,
}

Eq_Slot :: struct {
	type:     Eq_Slot_Loc,
	equipped: Ref,
	flags:    bit_set[Eq_Flag],
}

Anatomy :: struct {
	eq_slots: [dynamic; 1]Eq_Slot,
}

Access_Flag :: enum {
	Has_Access,
	Is_Open,
	Is_Door,
}

Access :: bit_set[Access_Flag]

Link :: struct {
	ref: Ref,
}

GameMem :: struct {
	entity:        SparseSet(Entity),
	request_queue: queue.Queue(Request),
	free_list:     queue.Queue(Id),
	// list of entity ids available for recycling
	hierarchy:     SparseSet(Hierarchy),
	parent:        [dynamic]Ref,
	show:          SparseSet(Show),
	health:        SparseSet(Health),
	exit:          SparseSet(Exitable),
	portable:      FlagSet(Portable_Flag),
	player:        SoaPool(Player),
	player_lookup: map[string]Ref,
	keyword:       map[string]u16,
	keyword_count: u16,
	anatomy:       SparseSet(Anatomy),
	access:        FlagSet(Access_Flag),
	link:          [dynamic]Ref,
	// list of entities to retire
	clean_up:      [dynamic]Ref,
	// subscribers to channel topics (unrelated to concurrency channels)
	channel:       [Ch_Topic][dynamic; MAX_CH_SUBSCRIBERS]ConnRef,
}

Room :: struct {
	name:  string,
	short: string,
	long:  string,
	id:    Id,
}

Child_Iter :: struct {
	start:        ^Hierarchy,
	current:      ^Hierarchy,
	clean_up:     [dynamic]Id,
	exclude:      Id,
	has_more:     bool,
	is_exclusive: bool,
}


///
/// Events
///

// Request Type
Rq_Type :: enum {
	Rq_Look,
	Rq_Look_At,
	Rq_Say,
	Rq_Move,
	Rq_Get,
	Rq_Drop,
	Rq_Inventory,
}

// A request to take an action or change state
Request :: struct {
	type:         Rq_Type,
	actor:        Ref,
	room:         Ref,
	args:         string,
	exit_keyword: Direction,
}

Ev_Type :: enum {
	Ev_Npc_Ignore,
	Ev_Say,
	Ev_Open_Door,
	Ev_Close_Door,
	Ev_Get,
	Ev_Drop,
	Ev_Depart,
	Ev_Arrive,
}

// A record of what transpired
Event :: struct {
	type:   Ev_Type,
	actor:  Id,
	target: Id,
	object: Id,
	text:   string,
}

Err_Act_Type :: enum {
	Err_Not_Found,
	Err_Already_Open,
	Err_Already_Closed,
	Err_Closed,
}

@(export)
game_init :: proc(channels: shared.Channels) {
	g_mem = new(GameMem)
	input_channel = channels.input_channel
	output_channel = channels.output_channel
	blocks_in = channels.blocks_in
	blocks_out = channels.blocks_out

	// Prepare
	sparse_set_init(&g_mem.entity, max_id = MAX_ENTITY_ID, dense_cap = MAX_ENTITY_ID)
	sparse_set_init(&g_mem.hierarchy, max_id = MAX_ENTITY_ID, dense_cap = MAX_ENTITY_ID)
	sparse_set_init(&g_mem.show, max_id = MAX_ENTITY_ID, dense_cap = MAX_ENTITY_ID)
	sparse_set_init(&g_mem.exit, max_id = MAX_ENTITY_ID, dense_cap = MAX_ENTITY_ID)
	soa_pool_init(&g_mem.player, max_id = MAX_ENTITY_ID, dense_cap = MAX_ENTITY_ID)
	sparse_set_init(&g_mem.anatomy, max_id = MAX_ENTITY_ID, dense_cap = MAX_ENTITY_ID)
	flag_set_init(&g_mem.portable, MAX_ENTITY_ID)
	flag_set_init(&g_mem.access, MAX_ENTITY_ID)
	g_mem.parent = make([dynamic]Ref, MAX_ENTITY_ID, MAX_ENTITY_ID)
	g_mem.link = make([dynamic]Ref, MAX_ENTITY_ID, MAX_ENTITY_ID)

	g_mem.keyword = make(map[string]u16)
	g_mem.keyword_count = 1

	// hierarchy has a special init step b/c we want to avoid using nulls for now
	sentinel := &g_mem.hierarchy.dense[0]

	sentinel^ = Hierarchy {
		first_kid = sentinel,
		next_sib  = sentinel,
		prev_sib  = sentinel,
	}

	// Populate
	ref1 := room_new(
		g_mem,
		Room{name = "North Room", long = "It's warm up here.", short = "", id = 1},
	)
	ref2 := room_new(
		g_mem,
		Room{name = "South Room", long = "It's cold down here.", short = "", id = 2},
	)
	ref3 := item_new(
		g_mem,
		Show {
			keyword = {keyword_insert("test"), keyword_insert("item")},
			name = "a test item",
			short = "a test item rests here.",
			long = "The test item is shiny.",
		},
	)
	ref4 := item_new(
		g_mem,
		Show {
			keyword = {keyword_insert("door"), keyword_insert("oak")},
			name = "a heavy oak door",
			short = "",
			long = "A sturdy door made out of oak.",
			is_hidden = true,
		},
	)
	prop_add(g_mem, ref4, Access{.Has_Access})
	child_append(g_mem, ref1, ref3)
	exit_add(&g_mem.exit, ref1.id, ExitData{to_ref = ref2, door = ref4, direction = .Dir_South})
	exit_add(&g_mem.exit, ref2.id, ExitData{to_ref = ref1, door = ref4, direction = .Dir_North})
}

@(export)
game_update :: proc() -> bool {
	wake_up: bool
	network_loop: ^nbio.Event_Loop
	// wake up the network thread at the end of the game loop
	// if there is any output to process
	defer if wake_up {
		nbio.wake_up(network_loop)
	}

	g_mem.clean_up = make([dynamic]Ref, context.temp_allocator)

	for {
		event, event_ok := chan.try_recv(input_channel)
		if !event_ok {
			break
		}
		wake_up = wake_up || event.type != .Disconnect
		network_loop = event.loop

		switch event.type {
		case .Command:
			process_command(g_mem, event)

		case .Connect:
			fmt.println("Connected!")
			// get game ref and communicate that to the network thread
			ref := player_new(g_mem, Player{conn_ref = event.conn_ref})
			// update game ref
			update_game_ref(event.conn_ref, ref)
			child_prepend(g_mem, SPAWN_ROOM, ref)
			try_look(g_mem, Request{type = .Rq_Look, actor = ref, room = SPAWN_ROOM})

		case .Disconnect:
			fmt.println("Disconnected!")
			entity_rmv_soft(g_mem, event.game_ref)
		}

	}

	process_requests(g_mem)

	// entity clean up is done at the 'frame' / pulse boundary
	for ref in g_mem.clean_up {
		entity_rmv_hard(g_mem, ref)
	}

	free_all(context.temp_allocator)

	return true
}

@(export)
game_shutdown :: proc() {
	free(g_mem)
}

@(export)
game_memory :: proc() -> rawptr {
	return g_mem
}

@(export)
game_hot_reloaded :: proc(mem: ^GameMem, channels: shared.Channels) {
	g_mem = mem
	input_channel = channels.input_channel
	output_channel = channels.output_channel
	blocks_in = channels.blocks_in
	blocks_out = channels.blocks_out
}

process_requests :: proc(g_mem: ^GameMem) {
	for {
		event := queue.pop_front_safe(&g_mem.request_queue) or_break
		switch event.type {
		case .Rq_Look:
			try_look(g_mem, event)
		case .Rq_Move:
			try_move(g_mem, event)
		case .Rq_Look_At:
			try_look_at(g_mem, event)
		case .Rq_Say:
			try_say(g_mem, event)
		case .Rq_Get:
			try_get(g_mem, event)
		case .Rq_Inventory:
			inventory(g_mem, event)
		case .Rq_Drop:
			try_drop(g_mem, event)
		}
	}
}

// Output to one recipient
output1 :: proc(str: string, conn_ref: ConnRef) {
	len := len(str)
	bytes := 0
	// stuff into the string into multiple blocks
	for pos := 0; pos < len; pos += bytes {
		block, ok := chan.recv(blocks_out)
		assert(ok, "Output block could not be retrieved from return channel!")
		bytes = min(len - pos, BLOCK_OUT_SIZE)
		copy(block[:bytes], str[pos:pos + bytes])
		chan.send(
			output_channel,
			UserOutput {
				num_recipients = 1,
				msg = string(block[:bytes]),
				game_ref = Ref{},
				conn_ref = conn_ref,
				block = block,
			},
		)
	}
}

// Output to one recipient with a ref.
// Looks up the conn_ref.
output1_via_ref :: proc(g_mem: ^GameMem, ref: Ref, str: string) -> bool {
	id := deref(g_mem, ref) or_return
	dense, index := soa_pool_get(&g_mem.player, id) or_return
	output1(str, dense[index].conn_ref)
	return true
}

// send to multiple recipients
// used for shared blocks
// e.g. the same message is broadcasted for all recipients
output_n :: proc(str: string, refs: []ConnRef) {
	// number of reads required for the shared block
	num_recipients := len(refs)
	len := len(str)
	bytes := 0
	// for each block, send to all conn
	for pos := 0; pos < len; pos += bytes {
		// shared block, which is read counted by the network thread
		// to determine when to recycle
		shared_block, ok := chan.recv(blocks_out)
		assert(ok, "Output block could not be retrieved from return channel!")
		bytes = min(len - pos, BLOCK_OUT_SIZE)
		dummy_ref := Ref{}
		copy(shared_block[:bytes], str[pos:pos + bytes])

		output := UserOutput {
			num_recipients = u8(num_recipients),
			msg            = string(shared_block[:bytes]),
			game_ref       = dummy_ref,
			block          = shared_block,
		}

		for conn_ref in refs {
			if conn_ref.id == INVALID_INDEX do continue
			output.conn_ref = conn_ref
			chan.send(output_channel, output)
		}
	}
}

// given a ref, return a valid id or fail
deref :: proc(state: ^GameMem, ref: Ref) -> (id: Id, is_valid: bool) {
	if ref.id == INVALID_INDEX do return
	entity := sparse_set_get_ptr(&state.entity, ref.id) or_return
	return ref.id, ref == entity.ref
}

deref_unsafe :: proc(state: ^GameMem, ref: Ref) -> Id {
	if ref.id == INVALID_INDEX do return INVALID_INDEX
	entity, ok := sparse_set_get_ptr(&state.entity, ref.id)
	if ok && ref == entity.ref {
		return ref.id
	}
	return INVALID_INDEX
}

deref_or_zero :: proc(state: ^GameMem, ref: ^Ref) -> (id: Id, is_valid: bool) {
	if ref.id == INVALID_INDEX do return
	entity, ok := sparse_set_get_ptr(&state.entity, ref.id)
	if !ok || ref^ != entity.ref {
		ref^ = {}
		return
	}

	return ref.id, true
}

is_ref_ok :: proc(state: ^GameMem, ref: Ref) -> bool {
	if ref.id == INVALID_INDEX do return false
	entity := sparse_set_get_ptr(&state.entity, ref.id) or_return
	return ref == entity.ref
}

entity_new_assign_id :: proc(g_mem: ^GameMem) -> Ref {
	id, ok := queue.pop_front_safe(&g_mem.free_list)
	if !(ok) {
		id = Id(len(g_mem.entity.dense))
	}
	return entity_new(g_mem, id)
}

entity_new :: proc(g_mem: ^GameMem, id: Id) -> Ref {
	entity := Entity {
		ref = Ref{id = id},
	}
	ptr, is_ok := sparse_set_try_insert(&g_mem.entity, id, entity)

	// if insertion fails because there already is data there
	if (!is_ok) {
		idx := g_mem.entity.sparse[id]
		ptr := &g_mem.entity.dense[idx]
		ptr.ref.generation += 1
	}

	return ptr.ref
}

entity_rmv_soft :: proc(g_mem: ^GameMem, ref: Ref) -> bool {
	id := ref.id
	if id == 0 {
		return true
	}
	entity, ok := sparse_set_get_ptr(&g_mem.entity, id)
	if !ok || entity.ref != ref {
		return false
	}
	entity.ref.generation += 1
	queue.push_back(&g_mem.free_list, ref.id)
	for prop in entity.property_set {
		prop_rmv(g_mem, ref, prop)
	}
	if players, i, is_conn := soa_pool_get(&g_mem.player, id); is_conn {
		conn := players[i].conn_ref
		for topic in entity.subscriptions {
			ch_unsubscribe(g_mem, id, conn, topic)
		}
	}
	return true
}

entity_rmv_hard :: proc(g_mem: ^GameMem, ref: Ref) -> bool {
	id := ref.id
	if id == 0 {
		return true
	}
	entity, ok := sparse_set_get_ptr(&g_mem.entity, id)
	if !ok || entity.ref != ref {
		return false
	}
	// remove all properties
	for prop in entity.property_set {
		prop_rmv(g_mem, ref, prop)
	}
	// unsubscribe all channels
	if players, i, is_conn := soa_pool_get(&g_mem.player, id); is_conn {
		conn := players[i].conn_ref
		for topic in entity.subscriptions {
			ch_unsubscribe(g_mem, id, conn, topic)
		}
	}
	// remove self from entity list
	sparse_set_remove(&g_mem.entity, id)
	queue.push_back(&g_mem.free_list, id)
	return true
}

has_property :: #force_inline proc(g_mem: ^GameMem, id: Id, property: Property) -> bool {
	entity, _ := sparse_set_get_ptr(&g_mem.entity, id)
	return property in entity.property_set
}

has_properties :: #force_inline proc(
	g_mem: ^GameMem,
	id: Id,
	properties: bit_set[Property],
) -> bool {
	entity, _ := sparse_set_get_ptr(&g_mem.entity, id)
	return properties <= entity.property_set
}

prop_add :: proc(g_mem: ^GameMem, ref: Ref, data: PropertyData) -> bool {
	id := deref(g_mem, ref) or_return
	property := data_to_property(data)
	if has_property(g_mem, id, property) do return false
	switch val in data {
	case Hierarchy:
		sparse_set_try_insert(&g_mem.hierarchy, id, val)
	case Show:
		sparse_set_try_insert(&g_mem.show, id, val)
	case Health:
		sparse_set_try_insert(&g_mem.health, id, val)
	case Exitable:
		sparse_set_try_insert(&g_mem.exit, id, val)
	case Player:
		soa_pool_insert(&g_mem.player, id, val)
	case Portable:
		flag_set_add(&g_mem.portable, id, val)
	case Anatomy:
		sparse_set_try_insert(&g_mem.anatomy, id, val)
	case Access:
		flag_set_add(&g_mem.access, id, val)
	case Link:
		g_mem.link[id] = val.ref
	}

	slot, ok := sparse_set_get_ptr(&g_mem.entity, id)
	if !ok do return false
	slot.property_set |= {property}
	return true
}

prop_rmv :: proc(g_mem: ^GameMem, ref: Ref, property: Property) -> bool {
	id := deref(g_mem, ref) or_return
	if !has_property(g_mem, id, property) do return false

	switch property {
	case .Hierarchy:
		child_prop_rmv(g_mem, id)
	case .Show:
		sparse_set_remove(&g_mem.show, id)
	case .Health:
		sparse_set_remove(&g_mem.health, id)
	case .Exitable:
		sparse_set_remove(&g_mem.exit, id)
	case .Player:
		soa_pool_remove(&g_mem.player, id)
	case .Portable:
		flag_set_rmv(&g_mem.portable, id)
	case .Anatomy:
		sparse_set_remove(&g_mem.anatomy, id)
	case .Access:
		access_flags := flag_set_get(g_mem.access, id) or_break
		flag_set_rmv(&g_mem.access, id)
		if .Is_Door in access_flags {
			room_id := deref(g_mem, g_mem.parent[id]) or_break
			exits := sparse_set_get_ptr(&g_mem.exit, room_id) or_break
			for &exit in exits.exit_list_sorted {
				if exit.door == ref {
					exit.door = {}
				}
			}
		}
	case .Link:
		link := g_mem.link[id]
		if is_ref_ok(g_mem, link) {
			append(&g_mem.clean_up, link)
		}

	case .None: // do nothing
	}
	slot := sparse_set_get_ptr(&g_mem.entity, id) or_return
	slot.property_set -= {property}

	return true
}

prop_get :: #force_inline proc(set: ^SparseSet($T), id: Id) -> (^T, bool) {
	return sparse_set_get_ptr(set, id)
}

data_to_property :: proc(data: PropertyData) -> Property {
	switch tag in data {
	case Hierarchy:
		return .Hierarchy
	case Show:
		return .Show
	case Health:
		return .Health
	case Exitable:
		return .Exitable
	case Player:
		return .Player
	case Portable:
		return .Portable
	case Anatomy:
		return .Anatomy
	case Access:
		return .Access
	case Link:
		return .Link
	case:
		return .None
	}
}

hierarchy_new :: proc(g_mem: GameMem) -> Hierarchy {
	invalid := &g_mem.hierarchy.dense[0]
	return Hierarchy{first_kid = invalid, next_sib = invalid, prev_sib = invalid}
}

child_move :: proc(g_mem: ^GameMem, child_ref: Ref, to_parent: Ref) -> bool {
	id := deref(g_mem, child_ref) or_return
	// prepending before removing will corrupt the child list
	child_rmv(g_mem, id) or_return
	child_prepend(g_mem, to_parent, child_ref) or_return
	return true
}

child_prop_rmv :: proc(g_mem: ^GameMem, id: Id) -> bool {
	ok := child_rmv(g_mem, id)
	g_mem.parent[id] = {}
	sparse_set_remove(&g_mem.hierarchy, id)
	return ok
}

child_rmv :: proc(g_mem: ^GameMem, id: Id) -> bool {
	child := sparse_set_get_ptr(&g_mem.hierarchy, id) or_return
	parent_id := deref(g_mem, g_mem.parent[id]) or_return
	parent := sparse_set_get_ptr(&g_mem.hierarchy, parent_id) or_return

	sentinel := &g_mem.hierarchy.dense[0]
	head := parent.first_kid
	// if the head of the list is child, get the new head
	new_head := head == child ? child.next_sib : head
	// ..and if new head is still the child, list has only one member.
	// Default to sentinel
	parent.first_kid = new_head == child ? sentinel : new_head
	child.prev_sib.next_sib = child.next_sib
	child.next_sib.prev_sib = child.prev_sib
	return true
}

// Insert child as the first kid of the parent
//
child_prepend :: proc(g_mem: ^GameMem, parent_ref: Ref, child_ref: Ref) -> bool {
	// you can't contain yourself!
	if parent_ref == child_ref do return false

	parent_id := deref(g_mem, parent_ref) or_return
	child_id := deref(g_mem, child_ref) or_return
	child := sparse_set_get_ptr(&g_mem.hierarchy, child_id) or_return
	parent := sparse_set_get_ptr(&g_mem.hierarchy, parent_id) or_return

	head := parent.first_kid
	sentinel := &g_mem.hierarchy.dense[0]

	is_empty := head == sentinel

	child.next_sib = is_empty ? child : head
	child.prev_sib = is_empty ? child : head.prev_sib
	child.prev_sib.next_sib = child
	child.next_sib.prev_sib = child
	parent.first_kid = child
	g_mem.parent[child_id] = parent_ref
	return true
}

// Insert child as the last kid of the parent
//
child_append :: proc(g_mem: ^GameMem, parent_ref: Ref, child_ref: Ref) -> bool {
	// you can't contain yourself!
	if parent_ref == child_ref do return false

	parent_id := deref(g_mem, parent_ref) or_return
	child_id := deref(g_mem, child_ref) or_return

	child := sparse_set_get_ptr(&g_mem.hierarchy, child_id) or_return
	parent := sparse_set_get_ptr(&g_mem.hierarchy, parent_id) or_return

	sentinel := &g_mem.hierarchy.dense[0]
	head := parent.first_kid

	is_empty := head == sentinel
	child.next_sib = is_empty ? child : head
	child.prev_sib = is_empty ? child : head.prev_sib
	child.next_sib.prev_sib = child
	child.prev_sib.next_sib = child

	parent.first_kid = is_empty ? child : head
	g_mem.parent[child_id] = parent_ref

	return true
}

exit_add :: proc(exits_by_entity: ^SparseSet(Exitable), id: Id, exit_data: ExitData) -> bool {
	if exit_data.direction == .Dir_None do return false
	data, ok := sparse_set_get_ptr(exits_by_entity, id)
	// if exit property does not exist for this id
	if !ok {
		new := Exitable{}
		append(&new.exit_list_sorted, ExitData{})
		sparse_set_try_insert(exits_by_entity, id, new)
		data, ok = sparse_set_get_ptr(exits_by_entity, id)
	}

	// since exits are sorted, search for index to inject
	idx, found := slice.binary_search_by(
	data.exit_list_sorted[:],
	exit_data.direction,
	proc(it: ExitData, key: Direction) -> slice.Ordering {
		// sort exits in reverse order (1 == largest, etc.)
		if int(it.direction) > int(key) do return .Greater
		if int(it.direction) < int(key) do return .Less
		return .Equal
	},
	)

	if (found) {
		data.exit_list_sorted[idx] = exit_data
		return true
	}
	data.sparse[exit_data.direction] = u8(idx)
	inject_at(&data.exit_list_sorted, idx, exit_data)

	return true
}

exit_rmv :: proc(data: ^Exitable, direction: Direction) -> bool {
	idx := data.sparse[direction]
	data.sparse[direction] = 0
	// ordered removal invalidates our sparse indexes, but retains sorting
	ordered_remove(&data.exit_list_sorted, idx)
	//..so shift the sparse values as well
	len := u8(len(data.exit_list_sorted))
	for i := idx; i < len; i += 1 {
		elem := data.exit_list_sorted[i]
		data.sparse[elem.direction] -= 1
	}
	return true
}

exit_get :: proc(exits: ^Exitable, direction: Direction) -> (exit_data: ^ExitData, ok: bool) {
	idx := exits.sparse[direction]
	if idx == INVALID_INDEX do return
	exit_data = &exits.exit_list_sorted[idx]
	assert(exit_data != nil)

	if !is_ref_ok(g_mem, exit_data.to_ref) {
		exit_rmv(exits, exit_data.direction)
		return
	}

	return exit_data, true
}

exit_reverse_lookup :: proc(exits: ^Exitable, ref: Ref) -> (^ExitData, bool) {
	for &exit_data in exits.exit_list_sorted[1:] {
		if exit_data.to_ref == ref {
			return &exit_data, true
		}
	}
	return nil, false
}

is_player :: proc(g_mem: GameMem, id: Id) -> bool {
	if int(id) >= len(g_mem.player.sparse) do return false
	return g_mem.player.sparse[id] > 0
}

room_new :: proc(g_mem: ^GameMem, room: Room) -> Ref {
	ref := entity_new(g_mem, room.id)
	hierarchy := hierarchy_new(g_mem^)
	hierarchy.ref = ref
	exits := Exitable{}
	append(&exits.exit_list_sorted, ExitData{})
	prop_add(g_mem, ref, hierarchy)
	prop_add(g_mem, ref, Show{name = room.name, short = room.short, long = room.long})
	prop_add(g_mem, ref, exits)
	return ref
}

item_new :: proc(g_mem: ^GameMem, show: Show) -> Ref {
	ref := entity_new_assign_id(g_mem)
	hierarchy := hierarchy_new(g_mem^)
	hierarchy.ref = ref
	prop_add(g_mem, ref, hierarchy)
	prop_add(g_mem, ref, show)
	prop_add(g_mem, ref, Portable{.Has_Portable})
	return ref
}

player_new :: proc(g_mem: ^GameMem, player: Player) -> Ref {
	ref := entity_new_assign_id(g_mem)
	hierarchy := hierarchy_new(g_mem^)
	hierarchy.ref = ref
	prop_add(g_mem, ref, hierarchy)
	prop_add(g_mem, ref, player)
	prop_add(
		g_mem,
		ref,
		Show {
			short = "A player is here.",
			long = "",
			name = "Player",
			keyword = {keyword_insert("player")},
		},
	)
	prop_add(
		g_mem,
		ref,
		Anatomy {
			eq_slots = {Eq_Slot{type = .Eq_Main_Hand, equipped = {}, flags = {.Eq_Can_Carry}}},
		},
	)
	ch_subscribe(g_mem, ref.id, .Ch_General)
	return ref
}

update_game_ref :: #force_inline proc(conn_ref: ConnRef, game_ref: Ref) {
	chan.send(output_channel, UserOutput{conn_ref = conn_ref, game_ref = game_ref})
}

keyword_insert :: proc(kw: string) -> u16 {
	keyword := &g_mem.keyword
	if id, ok := keyword[kw]; ok {
		return id
	}
	id := g_mem.keyword_count
	assert(id <= max(u16))
	keyword[kw] = id
	g_mem.keyword_count += 1
	return id
}

keyword_match :: proc(search_terms: []u16, in_keywords: []u16) -> bool {
	found_count := 0

	if len(in_keywords) == 0 {
		return false
	}

	for term in search_terms {
		_, found := slice.linear_search(in_keywords, term)
		if found {
			found_count += 1
		}
	}

	if found_count == len(search_terms) {
		return true
	}

	return false
}

// Converts space-separated keywords to lookup IDs.
string_to_kw_ids :: proc(
	lookup: ^map[string]u16,
	s: string,
	list: []u16,
	allocator := context.temp_allocator,
) -> (
	[]u16,
	bool,
) {
	i := 0
	s := s

	// convert keywords to lookup ids
	for word in strings.fields_iterator(&s) {
		if i >= len(list) do break
		id := lookup[word] or_continue
		list[i] = id
		i += 1
	}
	return list[:i], i > 0
}

to_child_iter :: proc(
	start: ^Hierarchy,
	exclude: Id = 0,
	allocator: runtime.Allocator = context.temp_allocator,
) -> Child_Iter {
	return Child_Iter {
		start = start,
		current = start,
		clean_up = make([dynamic]Id, allocator),
		exclude = exclude,
		has_more = start != nil && start.ref.id > 0,
	}
}

next_child :: proc(it: ^Child_Iter) -> (child_id: Id, cond: bool) {
	for it.has_more {
		child := it.current
		child_id, ref_ok := deref(g_mem, child.ref)
		it.current = child.next_sib
		it.has_more = child.next_sib != it.start
		if !ref_ok && child_id > 0 {
			append(&it.clean_up, child_id)
			continue
		}
		if child_id != it.exclude {
			return child_id, true
		}
	}

	// clean up any invalid children
	for id in it.clean_up {
		child_rmv(g_mem, id)
	}
	return 0, false
}

ch_subscribe :: proc(g_mem: ^GameMem, id: Id, topic: Ch_Topic) -> bool {
	entity := sparse_set_get_ptr(&g_mem.entity, id) or_return
	player, i := soa_pool_get(&g_mem.player, id) or_return
	if topic in entity.subscriptions {
		// err already subscribed	
		return false
	}

	append(&g_mem.channel[topic], player[i].conn_ref)
	entity.subscriptions |= {topic}
	return true
}

ch_unsubscribe :: proc(g_mem: ^GameMem, id: Id, conn: ConnRef, topic: Ch_Topic) -> bool {
	entity := sparse_set_get_ptr(&g_mem.entity, id) or_return

	if topic not_in entity.subscriptions {
		return false
	}

	chan := g_mem.channel[topic]
	for ref, i in chan {
		if ref == conn {
			unordered_remove(&chan, i)
			break
		}
	}

	entity.subscriptions -= {topic}
	return true
}

ref_get :: proc(g_mem: ^GameMem, id: Id) -> (ref: Ref, ok: bool) {
	entity := sparse_set_get_ptr(&g_mem.entity, id) or_return
	return entity.ref, true
}

map_err :: proc(val: $A, ok: bool, err: $B) -> (A, B) {
	if ok {
		return val, nil
	}
	return val, err
}
