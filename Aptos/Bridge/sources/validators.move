module dev::QiaraValidatorsV114 {
    use std::signer;
    use std::vector;
    use std::bcs;
    use aptos_std::simple_map::{Self as map, SimpleMap as Map};
    use aptos_std::from_bcs;
    use std::string::{String, utf8};

    use event::QiaraEventV1::{Self as Event};
    use dev::QiaraMarginV100::{Self as Margin, Access as MarginAccess};
    use dev::QiaraSharedV18::{Self as Shared, Access as SharedAccess};
    use dev::QiaraGenesisV4::{Self as Genesis};
    use dev::QiaraStorageV26::{Self as storage};
    use dev::QiaraTokensQiaraV100::{Self as TokensQiara, Access as TokensQiaraAccess};
    use dev::QiaraTokensCoreV100::{Self as TokensCore, Access as TokensCoreAccess};
    use dev::QiaraOracleV18::{Self as Oracle, Access as OracleAccess};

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
    // === ACCESS === //
    struct Access has store, key, drop {}
    struct Permission has store, key, drop, copy {}

    public fun give_access(s: &signer): Access {
        assert!(signer::address_of(s) == @dev, ERROR_NOT_ADMIN);
        Access {}
    }

    public fun give_permission(access: &Access): Permission {
        Permission {}
    }

    // === STRUCTS === //
    // list of all PENDING validators
    struct PendingValidators has key {
        list: vector<String>,
    }

    // list of all ACTIVE validators/relayers
    struct ActiveValidators has key {
        list: vector<String>,
        root: String,
        epoch: u64,
    }

    // list of all validators/relayers
    struct Validators has key {
        map: Map<String, Validator>,
    }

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
        total_staked: u256
    }

    // === INIT === //
    fun init_module(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        assert!(admin_addr == @dev, ERROR_NOT_ADMIN);
        move_to(admin, ActiveValidators { list: vector::empty<String>(), root: utf8(b""), epoch: 0 });
        move_to(admin, PendingValidators { list: vector::empty<String>() });
        move_to(admin, PerEpoch { 
            epoch: (Genesis::return_epoch() as u64), 
            total_credits: 0, 
            emissions: (TokensQiara::calculate_emissions() as u256),  
            total_weight: 0, 
            total_staked: Margin::get_total_staked_usd(), 
            vote_weights: map::new<String, u256>() 
        });
        move_to(admin, Validators { map: map::new<String, Validator>() });
        if (!exists<Permissions>(@dev)) {
            move_to(admin, Permissions { 
                tokens_qiara: TokensQiara::give_access(admin), 
                oracle: Oracle::give_access(admin), 
                shared: Shared::give_access(admin), 
                margin: Margin::give_access(admin), 
                tokens_core: TokensCore::give_access(admin)
            });
        };
    }

// === PLACEBO / TEST EVENT EMITTERS (NO STATE MUTATION) === //

    /// Emits a fake "Register Validator" event without modifying validator state.
    /// Pass `deleted_validator = ""` and `deleted_pubkey_evm_address = x""` to test pure addition.
    public entry fun test_emit_register_validator(
        signer: &signer,
        new_validator: String,
        deleted_validator: String,
        pubkey_evm_address: vector<u8>,
        deleted_pubkey_evm_address: vector<u8>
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

    /// Emits a fake "Change Validator Keys" event without modifying validator state.
    public entry fun test_emit_change_validator_keys(
        signer: &signer,
        shared: String,
        old_pubkey_evm_address: vector<u8>,
        pubkey_evm_address: vector<u8>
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

    // === PUBLIC FUNCTIONS === //
    public entry fun register_validator(
        signer: &signer,
        shared: String,
        pubkey_evm_address: vector<u8>
    ) acquires PendingValidators, ActiveValidators, Validators, Permissions {
        let signer_bytes = bcs::to_bytes(&signer::address_of(signer));
        Shared::assert_is_owner(signer_bytes, shared);

        assert!(vector::length(&pubkey_evm_address) == 20, ERROR_INVALID_ADDRESS_LENGTH);
        assert!(pubkey_evm_address != x"0000000000000000000000000000000000000000", ERROR_ZERO_ADDRESS);

        let min_power = (storage::expect_u64(storage::viewConstant(utf8(b"QiaraBridge"), utf8(b"MINIMUM_REQUIRED_VOTING_POWER"))) as u256);
        let own_power = Margin::get_user_total_staked_qiara(shared);
        assert!(own_power >= min_power, ERROR_INSUFFICIENT_VOTING_POWER);

        let active_validators = borrow_global_mut<ActiveValidators>(@dev);
        let pending_validators = borrow_global_mut<PendingValidators>(@dev);
        let validators = borrow_global_mut<Validators>(@dev);

        reg_validator(&mut pending_validators.list, active_validators, &mut validators.map, shared, pubkey_evm_address);
    }

    public entry fun dev_register_validator(
        signer: &signer, 
        shared: String, 
        validator: vector<u8>, // 32-byte BCS Aptos address of validator
        pubkey_evm_address: vector<u8>
    ) acquires PendingValidators, ActiveValidators, Validators, Permissions {
        assert!(signer::address_of(signer) == @dev, ERROR_NOT_ADMIN);
        assert!(vector::length(&validator) == 32, ERROR_INVALID_ADDRESS_LENGTH);
        assert!(vector::length(&pubkey_evm_address) == 20, ERROR_INVALID_ADDRESS_LENGTH);
        assert!(pubkey_evm_address != x"0000000000000000000000000000000000000000", ERROR_ZERO_ADDRESS);

        // Ensures `validator` is a real 32-byte Aptos owner/sub-owner of `shared`
        Shared::assert_is_sub_owner(shared, validator);
        
        let active_validators = borrow_global_mut<ActiveValidators>(@dev); 
        let pending_validators = borrow_global_mut<PendingValidators>(@dev); 
        let validators = borrow_global_mut<Validators>(@dev);

        reg_validator(&mut pending_validators.list, active_validators, &mut validators.map, shared, pubkey_evm_address);
    }

    // Interface for users/validators - Executes registration directly on-chain
    fun reg_validator(
        pending_validators: &mut vector<String>, 
        active_validators: &mut ActiveValidators, 
        validators: &mut Map<String, Validator>, 
        validator: String, 
        pubkey_evm_address: vector<u8>
    ) acquires Permissions {
        if (map::contains_key(validators, &validator)) {
            abort ERROR_VALIDATOR_ALREADY_REGISTERED
        };

    let existing_names = map::keys(validators);
        let k = vector::length(&existing_names);
        while (k > 0) {
            k = k - 1;
            let existing_val = map::borrow(validators, vector::borrow(&existing_names, k));
            assert!(existing_val.pubkey_evm_address != pubkey_evm_address, ERROR_EVM_ADDRESS_ALREADY_REGISTERED);
        };

        let validator_struct = Validator { 
            pubkey_evm_address: pubkey_evm_address, 
            isActive: true, 
            last_active: 0, 
            power: 0,
            snapshot: 0,
        };
        map::upsert(validators, validator, validator_struct);
        take_validator_snapshot_internal(validator, validators, pending_validators, active_validators);
    }

    // Combined entry interface for altering validator keys on-chain
    public entry fun change_validator_keys(
        signer: &signer, 
        shared: String, 
        pubkey_evm_address: vector<u8>
    ) acquires Validators {
        Shared::assert_is_sub_owner(shared, bcs::to_bytes(&signer::address_of(signer)));

        assert!(!vector::is_empty(&pubkey_evm_address), ERROR_KEYS_CANNOT_BE_EMPTY);

        let validators = borrow_global_mut<Validators>(@dev); 
        if (!map::contains_key(&validators.map, &shared)) {
            abort ERROR_VALIDATOR_DOESNT_EXISTS
        };

        let validator_struct = map::borrow_mut(&mut validators.map, &shared);
        let old_pubkey_evm_address = *&validator_struct.pubkey_evm_address;
        validator_struct.pubkey_evm_address = pubkey_evm_address;

        let data = vector[
            Event::create_data_struct(utf8(b"consensus_type"), utf8(b"string"), bcs::to_bytes(&utf8(b"zk"))),
            Event::create_data_struct(utf8(b"user"), utf8(b"vector<u8>"), bcs::to_bytes(&signer::address_of(signer))),
            Event::create_data_struct(utf8(b"shared"), utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(utf8(b"old_pubkey_evm_address"), utf8(b"vector<u8>"), bcs::to_bytes(&old_pubkey_evm_address)),
            Event::create_data_struct(utf8(b"pubkey_evm_address"), utf8(b"vector<u8>"), bcs::to_bytes(&pubkey_evm_address)),
        ];
        Event::emit_consensus_event(utf8(b"Change Validator Keys"), data);
    }

    public entry fun take_snapshot(signer: &signer, shared: String) acquires PendingValidators, ActiveValidators, Validators, Permissions {
        Shared::assert_is_sub_owner(shared, bcs::to_bytes(&signer::address_of(signer)));

        let current_epoch = (Genesis::return_epoch() as u64);
        let validators = borrow_global_mut<Validators>(@dev);
        
        // 1. Skip if this specific validator already snapshotted for this epoch
        let validator_struct = map::borrow(&validators.map, &shared);
        if (validator_struct.snapshot >= current_epoch) {
            return
        };

        // 2. Only borrow remaining resources if execution is needed (saves IO gas)
        let pending_validators = borrow_global_mut<PendingValidators>(@dev);
        let active_validators = borrow_global_mut<ActiveValidators>(@dev);

        take_validator_snapshot_internal(shared, &mut validators.map, &mut pending_validators.list, active_validators);
    }

    // === INTERNAL FUNCTIONS === //
    fun take_validator_snapshot_internal(
        validator: String, 
        validators: &mut Map<String, Validator>, 
        pending_validators: &mut vector<String>, 
        active_validators: &mut ActiveValidators
    ) acquires Permissions {
        let own_power = Margin::get_user_total_staked_qiara(validator);
        let pubkey_evm_address;

        // Scope the mutable borrow so it is released immediately after these updates
        {
            let validator_struct = map::borrow_mut(validators, &validator);
            validator_struct.power = own_power;
            validator_struct.snapshot = active_validators.epoch;

            pubkey_evm_address = *&validator_struct.pubkey_evm_address;
        };

        let len = vector::length(pending_validators);
        let i = 0;
        let already_exists = false;

        // Check if the validator is already in the pending list
        while (i < len) {
            let val = vector::borrow(pending_validators, i);
            if (val == &validator) {
                already_exists = true;
                break
            };
            i = i + 1;
        };

        let deleted_validator = utf8(b"");
        if (!already_exists) {
            if (len < 16) {
                // Case A: Room in the list, just add them
                vector::push_back(pending_validators, validator);
            } else {
                // Case B: List is full (16), find the weakest validator
                let min_power = own_power;
                let weakest_index = 0;
                let found_weakest = false;
                
                let j = 0;
                while (j < len) {
                    let current_pending = vector::borrow(pending_validators, j);
                    let current_validator_struct = map::borrow(validators, current_pending);
                    let current_power = current_validator_struct.power;
                    if (current_power < min_power) {
                        min_power = current_power;
                        weakest_index = j;
                        found_weakest = true;
                    };
                    j = j + 1;
                };

                // If we found someone weaker than the new validator, replace them
                if (found_weakest) {
                    deleted_validator = vector::remove(pending_validators, weakest_index);
                    vector::push_back(pending_validators, validator);
                };
            };

            let data = vector[
                Event::create_data_struct(utf8(b"consensus_type"), utf8(b"string"), bcs::to_bytes(&utf8(b"zk"))),
                Event::create_data_struct(utf8(b"new_validator"), utf8(b"string"), bcs::to_bytes(&validator)),
                Event::create_data_struct(utf8(b"deleted_validator"), utf8(b"string"), bcs::to_bytes(&deleted_validator)),
                Event::create_data_struct(utf8(b"pubkey_evm_address"), utf8(b"vector<u8>"), bcs::to_bytes(&pubkey_evm_address)),
            ];
            Event::emit_consensus_event(utf8(b"Register Validator"), data);
        };

        // Update active list if epoch progressed
        if (Genesis::return_epoch() > (active_validators.epoch as u256)) {
            let vect = vector::empty<String>();
            let active_keys = vector::empty<vector<u8>>();
            let current_pending_len = vector::length(pending_validators);
            while (current_pending_len > 0) {
                let xv = vector::borrow(pending_validators, current_pending_len - 1);
                vector::push_back(&mut vect, *xv);

                // Collect EVM address for each active validator
                let val_struct = map::borrow(validators, xv);
                vector::push_back(&mut active_keys, *&val_struct.pubkey_evm_address);

                current_pending_len = current_pending_len - 1;
            };
            active_validators.list = vect;
            active_validators.epoch = (Genesis::return_epoch() as u64);

            // Automatically sync the new active validators to Oracle and TokensQiara
            let permissions = borrow_global<Permissions>(@dev);
            Oracle::sync_active_validators(vect, &Oracle::give_permission(&permissions.oracle));
            TokensQiara::sync_validator_keys(active_keys, &TokensQiara::give_permission(&permissions.tokens_qiara));
        };
    }

    // === VIEW FUNCTIONS === //
    #[view]
    public fun return_all_validators(): Map<String, Validator> acquires Validators {
        let vars = borrow_global<Validators>(@dev);
        vars.map 
    }

    #[view]
    public fun return_all_active_parents(): vector<String> acquires ActiveValidators {
        let vars = borrow_global<ActiveValidators>(@dev);
        vars.list 
    }

    #[view]
    public fun return_all_active_validators_full(): (Map<String, Validator>, u64) acquires ActiveValidators, Validators {
        let vars = borrow_global<ActiveValidators>(@dev);
        let map = map::new<String, Validator>();

        let length = vector::length(&vars.list);
        while (length > 0) {
            let validator_addr = vector::borrow(&vars.list, length - 1);
            let validator = return_validator(*validator_addr);
            map::add(&mut map, *validator_addr, validator);
            length = length - 1;
        };
        (map, vars.epoch)
    }

    #[view]
    public fun return_certain_validators(certain_validators: vector<String>): Map<String, Validator> acquires Validators {
        let validators = map::keys(&borrow_global<Validators>(@dev).map);
        let map = map::new<String, Validator>();

        let length = vector::length(&validators);
        while (length > 0) {
            let validator_addr = vector::borrow(&validators, length - 1);
            if (vector::contains(&certain_validators, validator_addr)) {
                let validator = return_validator(*validator_addr);
                map::add(&mut map, *validator_addr, validator);
            };
            length = length - 1;
        };
        (map)
    }

    #[view]
    public fun return_validator(val: String): Validator acquires Validators {
        let vars = borrow_global<Validators>(@dev);
        if (!map::contains_key(&vars.map, &val)) {
            abort ERROR_VALIDATOR_DOESNT_EXISTS
        };
        return *map::borrow(&vars.map, &val)
    }

    #[view]
    public fun return_all_pending_validators(): vector<String> acquires PendingValidators {
        let vars = borrow_global<PendingValidators>(@dev);
        return vars.list
    }

    #[view]
    public fun return_per_epoch(): PerEpoch acquires PerEpoch {
        let vars = borrow_global<PerEpoch>(@dev);
        return *vars
    }

    #[view]
    public fun return_validator_raw(val: String): (vector<u8>, bool, u256, u64) acquires Validators {
        let vars = borrow_global<Validators>(@dev);
        if (!map::contains_key(&vars.map, &val)) {
            abort ERROR_VALIDATOR_DOESNT_EXISTS
        };
        let validator = map::borrow(&vars.map, &val);
        return (validator.pubkey_evm_address, validator.isActive, validator.power, validator.snapshot)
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
            let current_weight = map::borrow_mut(&mut per_epoch.vote_weights, &shared);
            *current_weight = *current_weight + vote_weight;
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
        let current_epoch = (Genesis::return_epoch() as u64);
        per_epoch.epoch = current_epoch;

        let total_weight = per_epoch.total_weight;
        if (total_weight == 0) return;

        let emissions = per_epoch.emissions;
        let total_credits = per_epoch.total_credits;

        let validators = map::keys(&per_epoch.vote_weights);
        let len = vector::length(&validators);

        assert!(total_weight > 0, ERROR_ZERO_AMOUNT);

        while (len > 0) {
            len = len - 1;
            let voter = vector::borrow(&validators, len);
            let weight = *map::borrow(&per_epoch.vote_weights, voter);

            // Cast to u128 to prevent overflow during multiplication
            let emission_reward = (((weight as u128) * (emissions as u128) / (total_weight as u128)) as u64);
            let credit_reward = (((weight as u128) * (total_credits as u128) / (total_weight as u128)) as u64);

            let user_addr_bytes = Shared::return_shared_owner(*voter);
            let user_address = from_bcs::to_address(user_addr_bytes);

            Margin::add_credit(
                *voter, 
                user_addr_bytes, 
                (credit_reward as u256), 
                Margin::give_permission(&permissions.margin)
            );

            let qiara_perm = TokensQiara::give_permission(&permissions.tokens_qiara);
            TokensQiara::mint_to_user(
                user_address, 
                emission_reward, 
                &qiara_perm
            );
        };

        // Reset
        per_epoch.total_credits = 0;
        per_epoch.total_weight = 0;
        per_epoch.vote_weights = map::new<String, u256>();
        per_epoch.emissions = (TokensQiara::calculate_emissions() as u256);
    }
}