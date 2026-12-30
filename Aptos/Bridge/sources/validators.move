module dev::QiaraValidatorsV117 {
    use std::signer;
    use std::vector;
    use std::bcs;
    use std::string::{String, utf8};
    use aptos_std::simple_map::{Self as map, SimpleMap as Map};
    use aptos_std::from_bcs;
    use aptos_std::aptos_hash::keccak256;
    use aptos_framework::timestamp;
    use aptos_framework::randomness;

    use event::QiaraEventV1::{Self as Event};
    use dev::QiaraMarginV102::{Self as Margin, Access as MarginAccess};
    use dev::QiaraSharedV18::{Self as Shared, Access as SharedAccess};
    use dev::QiaraGenesisV4::{Self as Genesis};
    use dev::QiaraStorageV26::{Self as storage};
    use dev::QiaraTokensQiaraV102::{Self as TokensQiara, Access as TokensQiaraAccess};
    use dev::QiaraTokensCoreV102::{Self as TokensCore, Access as TokensCoreAccess};
    use dev::QiaraOracleV19::{Self as Oracle, Access as OracleAccess};

    // === ERRORS === //
    const ERROR_NOT_ADMIN: u64 = 0;
    const ERROR_NOT_VALIDATOR: u64 = 1;
    const ERROR_VALIDATOR_ALREADY_REGISTERED: u64 = 2;
    const ERROR_VALIDATOR_DOESNT_EXISTS: u64 = 3;
    const ERROR_NOT_REGISTERED_VALIDATOR: u64 = 4;
    const ERROR_KEYS_CANNOT_BE_EMPTY: u64 = 6;
    const ERROR_ZERO_AMOUNT: u64 = 7;
    const ERROR_INVALID_ADDRESS_LENGTH: u64 = 8;
    const ERROR_ZERO_ADDRESS: u64 = 9;
    const ERROR_EVM_ADDRESS_ALREADY_REGISTERED: u64 = 10;
    const ERROR_INSUFFICIENT_VOTING_POWER: u64 = 11;
    const ERROR_NOT_IN_COMMITTEE: u64 = 12;
    // === ACCESS & PERMISSIONS === //
    struct Access has store, key, drop {}
    struct Permission has store, key, drop, copy {}

    public fun give_access(s: &signer): Access {
        assert!(signer::address_of(s) == @dev, ERROR_NOT_ADMIN);
        Access {}
    }

    public fun give_permission(_access: &Access): Permission {
        Permission {}
    }

    // === STRUCTS === //
    struct CommitteeState has key {
        epoch_seed: vector<u8>,
        fallback_timeout_secs: u64,
    }

    struct PendingValidators has key { list: vector<String> }

    struct ActiveValidators has key {
        list: vector<String>,
        root: String,
        epoch: u64,
    }

    struct Validators has key { map: Map<String, Validator> }

    struct Validator has key, store, copy, drop {
        pubkey_evm_address: vector<u8>,
        isActive: bool,
        last_active: u64,
        power: u256,
        snapshot: u64,
    }

    struct Permissions has key {
        shared: SharedAccess,
        margin: MarginAccess,
        tokens_core: TokensCoreAccess,
        oracle: OracleAccess,
        tokens_qiara: TokensQiaraAccess,
    }

    struct PerEpoch has copy, key, store {
        epoch: u64,
        total_credits: u256,
        emissions: u256,
        total_weight: u256,
        vote_weights: Map<String, u256>,
        total_staked: u256,
    }

    // === INIT === //
    fun init_module(admin: &signer) {
        assert!(signer::address_of(admin) == @dev, ERROR_NOT_ADMIN);
        if (!exists<CommitteeState>(@dev)) {
            move_to(admin, CommitteeState {
                epoch_seed: keccak256(b"initial_seed"),
                fallback_timeout_secs: 10,
            });
        };
        move_to(admin, ActiveValidators { list: vector::empty(), root: utf8(b""), epoch: 0 });
        move_to(admin, PendingValidators { list: vector::empty() });
        move_to(admin, PerEpoch {
            epoch: (Genesis::return_epoch() as u64),
            total_credits: 0,
            emissions: (TokensQiara::calculate_emissions() as u256),
            total_weight: 0,
            total_staked: Margin::get_total_staked_usd(),
            vote_weights: map::new(),
        });
        move_to(admin, Validators { map: map::new() });
        if (!exists<Permissions>(@dev)) {
            move_to(admin, Permissions {
                tokens_qiara: TokensQiara::give_access(admin),
                oracle: Oracle::give_access(admin),
                shared: Shared::give_access(admin),
                margin: Margin::give_access(admin),
                tokens_core: TokensCore::give_access(admin),
            });
        };
    }

    /// One-time helper when upgrading an existing deployment where init_module won't re-run.
    public entry fun init_committee_state(admin: &signer) {
        assert!(signer::address_of(admin) == @dev, ERROR_NOT_ADMIN);
        if (!exists<CommitteeState>(@dev)) {
            move_to(admin, CommitteeState {
                epoch_seed: keccak256(b"initial_seed"),
                fallback_timeout_secs: 10,
            });
        };
    }

    /// Callable by anyone via tx to refresh epoch_seed with true Aptos VRF randomness.
    #[randomness]
    entry fun rotate_epoch_seed(_caller: &signer) acquires CommitteeState, Permissions {
        let new_seed = randomness::bytes(32);
        if (exists<CommitteeState>(@dev)) {
            borrow_global_mut<CommitteeState>(@dev).epoch_seed = new_seed;
        };
        let permissions = borrow_global<Permissions>(@dev);
        Oracle::sync_epoch_seed(new_seed, &Oracle::give_permission(&permissions.oracle));
    }

    // === COMMITTEE HELPERS === //
    fun read_u64_le(b: &vector<u8>): u64 {
        let res: u64 = 0;
        let i: u8 = 0;
        while (i < 8) {
            res = res | ((*vector::borrow(b, (i as u64)) as u64) << (i * 8));
            i = i + 1;
        };
        res
    }

    public fun select_committee_indices(
        seed: &vector<u8>,
        event_id: &vector<u8>,
        total: u64,
        committee_size: u64,
    ): vector<u64> {
        let eff = if (total < committee_size) total else committee_size;
        let out = vector::empty<u64>();
        if (eff == 0) return out;

        let base_in = *seed;
        vector::append(&mut base_in, *event_id);
        let base = keccak256(base_in);

        let counter: u64 = 0;
        while (vector::length(&out) < eff) {
            let buf = base;
            vector::append(&mut buf, bcs::to_bytes(&counter));
            let idx = read_u64_le(&keccak256(buf)) % total;
            counter = counter + 1;
            if (!vector::contains(&out, &idx)) vector::push_back(&mut out, idx);
        };
        out
    }

    public fun is_validator_in_committee_with_seed(
        validator: String,
        seed: &vector<u8>,
        event_id: &vector<u8>,
        committee_size: u64,
    ): bool acquires ActiveValidators {
        let active = &borrow_global<ActiveValidators>(@dev).list;
        let total = vector::length(active);
        if (total == 0) return false;
        let (found, my_idx) = vector::index_of(active, &validator);
        if (!found) return false;
        if (total <= committee_size) return true;
        let picked = select_committee_indices(seed, event_id, total, committee_size);
        vector::contains(&picked, &my_idx)
    }

    public fun assert_committee_with_seed_or_fallback(
        validator: String,
        seed: &vector<u8>,
        event_id: &vector<u8>,
        committee_size: u64,
        first_seen: u64,
    ) acquires ActiveValidators, CommitteeState {
        if (is_validator_in_committee_with_seed(validator, seed, event_id, committee_size)) return;
        let timeout = if (exists<CommitteeState>(@dev)) {
            borrow_global<CommitteeState>(@dev).fallback_timeout_secs
        } else { 10 };
        assert!(first_seen > 0 && timestamp::now_seconds() >= first_seen + timeout, ERROR_NOT_IN_COMMITTEE);
    }

    public fun assert_committee_or_fallback(
        validator: String,
        event_id: &vector<u8>,
        committee_size: u64,
        first_seen: u64,
    ) acquires ActiveValidators, CommitteeState {
        let seed = get_epoch_seed();
        assert_committee_with_seed_or_fallback(validator, &seed, event_id, committee_size, first_seen);
    }

    public fun get_epoch_seed(): vector<u8> acquires CommitteeState {
        if (exists<CommitteeState>(@dev)) {
            borrow_global<CommitteeState>(@dev).epoch_seed
        } else {
            keccak256(b"initial_seed")
        }
    }

    public fun mark_active(val: String, _perm: &Permission) acquires Validators {
        let m = &mut borrow_global_mut<Validators>(@dev).map;
        if (map::contains_key(m, &val)) {
            map::borrow_mut(m, &val).last_active = timestamp::now_seconds();
        };
    }

    #[view]
    public fun get_committee_info(): (vector<String>, vector<u8>, u64) acquires ActiveValidators, CommitteeState {
        let av = borrow_global<ActiveValidators>(@dev);
        (av.list, get_epoch_seed(), av.epoch)
    }

#[view]
    public fun get_selected_validators(
        event_id: vector<u8>,
        committee_size: u64,
    ): vector<String> acquires ActiveValidators, CommitteeState {
        let active = &borrow_global<ActiveValidators>(@dev).list;
        let total = vector::length(active);
        if (total == 0) return vector::empty();
        let seed = get_epoch_seed();
        let idxs = select_committee_indices(&seed, &event_id, total, committee_size);
        let out = vector::empty<String>();
        let i = 0;
        while (i < vector::length(&idxs)) {
            vector::push_back(&mut out, *vector::borrow(active, *vector::borrow(&idxs, i)));
            i = i + 1;
        };
        out
    }

    #[view]
    public fun get_selected_validators_with_seed(
        seed: vector<u8>,
        event_id: vector<u8>,
        committee_size: u64,
    ): vector<String> acquires ActiveValidators {
        let active = &borrow_global<ActiveValidators>(@dev).list;
        let total = vector::length(active);
        if (total == 0) return vector::empty();
        let idxs = select_committee_indices(&seed, &event_id, total, committee_size);
        let out = vector::empty<String>();
        let i = 0;
        while (i < vector::length(&idxs)) {
            vector::push_back(&mut out, *vector::borrow(active, *vector::borrow(&idxs, i)));
            i = i + 1;
        };
        out
    }

    // === PLACEBO / TEST EVENT EMITTERS === //
    public entry fun test_emit_register_validator(
        signer: &signer,
        new_validator: String,
        deleted_validator: String,
        pubkey_evm_address: vector<u8>,
        deleted_pubkey_evm_address: vector<u8>,
    ) {
        assert!(signer::address_of(signer) == @dev, ERROR_NOT_ADMIN);
        assert!(vector::length(&pubkey_evm_address) == 20, ERROR_INVALID_ADDRESS_LENGTH);
        if (!vector::is_empty(&deleted_pubkey_evm_address)) {
            assert!(vector::length(&deleted_pubkey_evm_address) == 20, ERROR_INVALID_ADDRESS_LENGTH);
        };
        let data = vector[
            Event::create_data_struct(utf8(b"consensus_type"), utf8(b"string"), bcs::to_bytes(&utf8(b"zk"))),
            Event::create_data_struct(utf8(b"new_validator"), utf8(b"string"), bcs::to_bytes(&new_validator)),
            Event::create_data_struct(utf8(b"deleted_validator"), utf8(b"string"), bcs::to_bytes(&deleted_validator)),
            Event::create_data_struct(utf8(b"pubkey_evm_address"), utf8(b"vector<u8>"), bcs::to_bytes(&pubkey_evm_address)),
            Event::create_data_struct(utf8(b"deleted_pubkey_evm_address"), utf8(b"vector<u8>"), bcs::to_bytes(&deleted_pubkey_evm_address)),
        ];
        Event::emit_validators_event(utf8(b"Register Validator"), data);
    }

    public entry fun test_emit_change_validator_keys(
        signer: &signer,
        shared: String,
        old_pubkey_evm_address: vector<u8>,
        pubkey_evm_address: vector<u8>,
    ) {
        assert!(signer::address_of(signer) == @dev, ERROR_NOT_ADMIN);
        assert!(vector::length(&old_pubkey_evm_address) == 20, ERROR_INVALID_ADDRESS_LENGTH);
        assert!(vector::length(&pubkey_evm_address) == 20, ERROR_INVALID_ADDRESS_LENGTH);
        let data = vector[
            Event::create_data_struct(utf8(b"consensus_type"), utf8(b"string"), bcs::to_bytes(&utf8(b"zk"))),
            Event::create_data_struct(utf8(b"user"), utf8(b"vector<u8>"), bcs::to_bytes(&signer::address_of(signer))),
            Event::create_data_struct(utf8(b"shared"), utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(utf8(b"old_pubkey_evm_address"), utf8(b"vector<u8>"), bcs::to_bytes(&old_pubkey_evm_address)),
            Event::create_data_struct(utf8(b"pubkey_evm_address"), utf8(b"vector<u8>"), bcs::to_bytes(&pubkey_evm_address)),
        ];
        Event::emit_validators_event(utf8(b"Change Validator Keys"), data);
    }

    // === REGISTRATION & SNAPSHOTS === //
    public entry fun register_validator(
        signer: &signer,
        shared: String,
        pubkey_evm_address: vector<u8>,
    ) acquires PendingValidators, ActiveValidators, Validators, Permissions, CommitteeState {
        Shared::assert_is_owner(bcs::to_bytes(&signer::address_of(signer)), shared);
        assert!(vector::length(&pubkey_evm_address) == 20, ERROR_INVALID_ADDRESS_LENGTH);
        assert!(pubkey_evm_address != x"0000000000000000000000000000000000000000", ERROR_ZERO_ADDRESS);

        let min_power = (storage::expect_u64(storage::viewConstant(utf8(b"QiaraBridge"), utf8(b"MINIMUM_REQUIRED_VOTING_POWER"))) as u256);
        assert!(Margin::get_user_total_staked_qiara(shared) >= min_power, ERROR_INSUFFICIENT_VOTING_POWER);

        let active_validators = borrow_global_mut<ActiveValidators>(@dev);
        let pending_validators = borrow_global_mut<PendingValidators>(@dev);
        let validators = borrow_global_mut<Validators>(@dev);
        reg_validator(&mut pending_validators.list, active_validators, &mut validators.map, shared, pubkey_evm_address);
    }

    public entry fun dev_register_validator(
        signer: &signer,
        shared: String,
        validator: vector<u8>,
        pubkey_evm_address: vector<u8>,
    ) acquires PendingValidators, ActiveValidators, Validators, Permissions, CommitteeState {
        assert!(signer::address_of(signer) == @dev, ERROR_NOT_ADMIN);
        assert!(vector::length(&validator) == 32, ERROR_INVALID_ADDRESS_LENGTH);
        assert!(vector::length(&pubkey_evm_address) == 20, ERROR_INVALID_ADDRESS_LENGTH);
        assert!(pubkey_evm_address != x"0000000000000000000000000000000000000000", ERROR_ZERO_ADDRESS);
        Shared::assert_is_sub_owner(shared, validator);

        let active_validators = borrow_global_mut<ActiveValidators>(@dev);
        let pending_validators = borrow_global_mut<PendingValidators>(@dev);
        let validators = borrow_global_mut<Validators>(@dev);
        reg_validator(&mut pending_validators.list, active_validators, &mut validators.map, shared, pubkey_evm_address);
    }

    fun reg_validator(
        pending_validators: &mut vector<String>,
        active_validators: &mut ActiveValidators,
        validators: &mut Map<String, Validator>,
        validator: String,
        pubkey_evm_address: vector<u8>,
    ) acquires Permissions, CommitteeState {
        if (map::contains_key(validators, &validator)) abort ERROR_VALIDATOR_ALREADY_REGISTERED;
        let existing_names = map::keys(validators);
        let k = vector::length(&existing_names);
        while (k > 0) {
            k = k - 1;
            let existing_val = map::borrow(validators, vector::borrow(&existing_names, k));
            assert!(existing_val.pubkey_evm_address != pubkey_evm_address, ERROR_EVM_ADDRESS_ALREADY_REGISTERED);
        };
        map::upsert(validators, validator, Validator {
            pubkey_evm_address,
            isActive: true,
            last_active: 0,
            power: 0,
            snapshot: 0,
        });
        take_validator_snapshot_internal(validator, validators, pending_validators, active_validators);
    }

    public entry fun change_validator_keys(
        signer: &signer,
        shared: String,
        pubkey_evm_address: vector<u8>,
    ) acquires Validators {
        Shared::assert_is_sub_owner(shared, bcs::to_bytes(&signer::address_of(signer)));
        assert!(!vector::is_empty(&pubkey_evm_address), ERROR_KEYS_CANNOT_BE_EMPTY);

        let validators = borrow_global_mut<Validators>(@dev);
        if (!map::contains_key(&validators.map, &shared)) abort ERROR_VALIDATOR_DOESNT_EXISTS;
        let v = map::borrow_mut(&mut validators.map, &shared);
        let old_pubkey_evm_address = *&v.pubkey_evm_address;
        v.pubkey_evm_address = pubkey_evm_address;

        let data = vector[
            Event::create_data_struct(utf8(b"consensus_type"), utf8(b"string"), bcs::to_bytes(&utf8(b"zk"))),
            Event::create_data_struct(utf8(b"user"), utf8(b"vector<u8>"), bcs::to_bytes(&signer::address_of(signer))),
            Event::create_data_struct(utf8(b"shared"), utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(utf8(b"old_pubkey_evm_address"), utf8(b"vector<u8>"), bcs::to_bytes(&old_pubkey_evm_address)),
            Event::create_data_struct(utf8(b"pubkey_evm_address"), utf8(b"vector<u8>"), bcs::to_bytes(&pubkey_evm_address)),
        ];
        Event::emit_consensus_event(utf8(b"Change Validator Keys"), data);
    }

    public entry fun take_snapshot(
        signer: &signer,
        shared: String,
    ) acquires PendingValidators, ActiveValidators, Validators, Permissions, CommitteeState {
        Shared::assert_is_sub_owner(shared, bcs::to_bytes(&signer::address_of(signer)));
        let current_epoch = (Genesis::return_epoch() as u64);
        let validators = borrow_global_mut<Validators>(@dev);
        if (map::borrow(&validators.map, &shared).snapshot >= current_epoch) return;

        let pending_validators = borrow_global_mut<PendingValidators>(@dev);
        let active_validators = borrow_global_mut<ActiveValidators>(@dev);
        take_validator_snapshot_internal(shared, &mut validators.map, &mut pending_validators.list, active_validators);
    }

    fun take_validator_snapshot_internal(
        validator: String,
        validators: &mut Map<String, Validator>,
        pending_validators: &mut vector<String>,
        active_validators: &mut ActiveValidators,
    ) acquires Permissions, CommitteeState {
        let current_epoch = (Genesis::return_epoch() as u64);
        let own_power = Margin::get_user_total_staked_qiara(validator);
        let pubkey_evm_address;
        {
            let v = map::borrow_mut(validators, &validator);
            v.power = own_power;
            v.snapshot = current_epoch;
            pubkey_evm_address = *&v.pubkey_evm_address;
        };

        let len = vector::length(pending_validators);
        let added = false;
        let deleted_validator = utf8(b"");

        if (!vector::contains(pending_validators, &validator)) {
            let max_active = storage::expect_u64(storage::viewConstant(utf8(b"QiaraGovernance"), utf8(b"MAXIMUM_ACTIVE_VALIDATORS")));
            if (len < max_active) {
                vector::push_back(pending_validators, validator);
                added = true;
            } else {
                let min_power = own_power;
                let weakest_index = 0;
                let found_weakest = false;
                let j = 0;
                while (j < len) {
                    let current_power = map::borrow(validators, vector::borrow(pending_validators, j)).power;
                    if (current_power < min_power) {
                        min_power = current_power;
                        weakest_index = j;
                        found_weakest = true;
                    };
                    j = j + 1;
                };
                if (found_weakest) {
                    deleted_validator = vector::remove(pending_validators, weakest_index);
                    vector::push_back(pending_validators, validator);
                    added = true;
                };
            };

            if (added) {
                let data = vector[
                    Event::create_data_struct(utf8(b"consensus_type"), utf8(b"string"), bcs::to_bytes(&utf8(b"zk"))),
                    Event::create_data_struct(utf8(b"new_validator"), utf8(b"string"), bcs::to_bytes(&validator)),
                    Event::create_data_struct(utf8(b"deleted_validator"), utf8(b"string"), bcs::to_bytes(&deleted_validator)),
                    Event::create_data_struct(utf8(b"pubkey_evm_address"), utf8(b"vector<u8>"), bcs::to_bytes(&pubkey_evm_address)),
                ];
                Event::emit_consensus_event(utf8(b"Register Validator"), data);
            };
        };

        if (current_epoch > active_validators.epoch) {
            let vect = vector::empty<String>();
            let active_keys = vector::empty<vector<u8>>();
            let n = vector::length(pending_validators);
            while (n > 0) {
                n = n - 1;
                let xv = vector::borrow(pending_validators, n);
                vector::push_back(&mut vect, *xv);
                vector::push_back(&mut active_keys, *&map::borrow(validators, xv).pubkey_evm_address);
            };
            active_validators.list = vect;
            active_validators.epoch = current_epoch;

            let seed_in = bcs::to_bytes(&current_epoch);
            vector::append(&mut seed_in, bcs::to_bytes(&timestamp::now_microseconds()));
            vector::append(&mut seed_in, bcs::to_bytes(&vect));
            let new_seed = keccak256(seed_in);
            if (exists<CommitteeState>(@dev)) {
                borrow_global_mut<CommitteeState>(@dev).epoch_seed = new_seed;
            };

            let permissions = borrow_global<Permissions>(@dev);
            Oracle::sync_active_validators(vect, &Oracle::give_permission(&permissions.oracle));
            Oracle::sync_epoch_seed(new_seed, &Oracle::give_permission(&permissions.oracle));
            TokensQiara::sync_validator_keys(active_keys, &TokensQiara::give_permission(&permissions.tokens_qiara));
        };
    }

    // === VIEW FUNCTIONS === //
    #[view]
    public fun return_all_validators(): Map<String, Validator> acquires Validators {
        borrow_global<Validators>(@dev).map
    }

    #[view]
    public fun return_all_active_parents(): vector<String> acquires ActiveValidators {
        borrow_global<ActiveValidators>(@dev).list
    }

    #[view]
    public fun return_all_active_validators_full(): (Map<String, Validator>, u64) acquires ActiveValidators, Validators {
        let vars = borrow_global<ActiveValidators>(@dev);
        let m = map::new<String, Validator>();
        let len = vector::length(&vars.list);
        while (len > 0) {
            len = len - 1;
            let addr = vector::borrow(&vars.list, len);
            map::add(&mut m, *addr, return_validator(*addr));
        };
        (m, vars.epoch)
    }

    #[view]
    public fun return_certain_validators(certain_validators: vector<String>): Map<String, Validator> acquires Validators {
        let keys = map::keys(&borrow_global<Validators>(@dev).map);
        let m = map::new<String, Validator>();
        let len = vector::length(&keys);
        while (len > 0) {
            len = len - 1;
            let addr = vector::borrow(&keys, len);
            if (vector::contains(&certain_validators, addr)) {
                map::add(&mut m, *addr, return_validator(*addr));
            };
        };
        m
    }

    #[view]
    public fun return_validator(val: String): Validator acquires Validators {
        let vars = borrow_global<Validators>(@dev);
        if (!map::contains_key(&vars.map, &val)) abort ERROR_VALIDATOR_DOESNT_EXISTS;
        *map::borrow(&vars.map, &val)
    }

    #[view]
    public fun return_all_pending_validators(): vector<String> acquires PendingValidators {
        borrow_global<PendingValidators>(@dev).list
    }

    #[view]
    public fun return_per_epoch(): PerEpoch acquires PerEpoch {
        *borrow_global<PerEpoch>(@dev)
    }

    #[view]
    public fun return_validator_raw(val: String): (vector<u8>, bool, u256, u64) acquires Validators {
        let vars = borrow_global<Validators>(@dev);
        if (!map::contains_key(&vars.map, &val)) abort ERROR_VALIDATOR_DOESNT_EXISTS;
        let v = map::borrow(&vars.map, &val);
        (v.pubkey_evm_address, v.isActive, v.power, v.snapshot)
    }

    public fun acrue_modularity_fee(shared: String, user: vector<u8>) acquires Permissions, PerEpoch {
        let per_epoch = borrow_global_mut<PerEpoch>(@dev);
        let flat_usd_fee = (storage::expect_u64(storage::viewConstant(utf8(b"QiaraBridge"), utf8(b"FLAT_USD_FEE"))) as u256);
        Margin::remove_credit(shared, user, flat_usd_fee, Margin::give_permission(&borrow_global<Permissions>(@dev).margin));
        per_epoch.total_credits = per_epoch.total_credits + flat_usd_fee;
    }

    public fun acrue_vote(shared: String, vote_weight: u256) acquires PerEpoch, Permissions {
        let per_epoch = borrow_global_mut<PerEpoch>(@dev);
        if (map::contains_key(&per_epoch.vote_weights, &shared)) {
            let w = map::borrow_mut(&mut per_epoch.vote_weights, &shared);
            *w = *w + vote_weight;
        } else {
            map::add(&mut per_epoch.vote_weights, shared, vote_weight);
        };
        per_epoch.total_weight = per_epoch.total_weight + vote_weight;

        if ((Genesis::return_epoch() as u64) > per_epoch.epoch) {
            let permissions = borrow_global<Permissions>(@dev);
            distribute_rewards(per_epoch, permissions);
        };
    }

    public entry fun trigger_epoch_distribution() acquires PerEpoch, Permissions {
        let per_epoch = borrow_global_mut<PerEpoch>(@dev);
        if ((Genesis::return_epoch() as u64) > per_epoch.epoch) {
            let permissions = borrow_global<Permissions>(@dev);
            distribute_rewards(per_epoch, permissions);
        };
    }

    fun distribute_rewards(per_epoch: &mut PerEpoch, permissions: &Permissions) {
        per_epoch.epoch = (Genesis::return_epoch() as u64);
        let total_weight = per_epoch.total_weight;
        if (total_weight == 0) return;

        let emissions = per_epoch.emissions;
        let total_credits = per_epoch.total_credits;
        let validators = map::keys(&per_epoch.vote_weights);
        let len = vector::length(&validators);

        while (len > 0) {
            len = len - 1;
            let voter = vector::borrow(&validators, len);
            let weight = *map::borrow(&per_epoch.vote_weights, voter);
            let emission_reward = (((weight as u128) * (emissions as u128) / (total_weight as u128)) as u64);
            let credit_reward = (((weight as u128) * (total_credits as u128) / (total_weight as u128)) as u64);
            let user_addr_bytes = Shared::return_shared_owner(*voter);
            let user_address = from_bcs::to_address(user_addr_bytes);

            Margin::add_credit(*voter, user_addr_bytes, (credit_reward as u256), Margin::give_permission(&permissions.margin));
            TokensQiara::mint_to_user(user_address, emission_reward, &TokensQiara::give_permission(&permissions.tokens_qiara));
        };

        per_epoch.total_credits = 0;
        per_epoch.total_weight = 0;
        per_epoch.vote_weights = map::new();
        per_epoch.emissions = (TokensQiara::calculate_emissions() as u256);
    }
}