module dev::QiaraBridgeV116 {
    use std::signer;
    use std::string::{String, utf8};
    use std::vector;
    use std::table::{Self as table, Table};
    use std::timestamp;
    use std::bcs;
    use std::option;
    use aptos_std::bcs_stream;
    use aptos_std::simple_map::{Self as map, SimpleMap as Map};
    use aptos_std::secp256k1;
    use aptos_std::aptos_hash::keccak256;
    use aptos_framework::randomness;

    use event::QiaraEventV1 as Event;
    use dev::QiaraStorageV26 as storage;
    use dev::QiaraSharedV18::{Self as Shared, Access as SharedAccess};
    use dev::QiaraTokensCoreV102::{Self as TokensCore, Access as TokensCoreAccess};
    use dev::QiaraTokensQiaraV102::{Self as TokensQiara, Access as TokensQiaraAccess};
    use dev::QiaraTokensOmnichainV102::{Self as TokensOmnichain, Access as TokensOmnichainAccess};
    use dev::QiaraVaultsV127::{Self as Market, Access as MarketAccess};
    use dev::QiaraGovernanceV46::{Self as Governance, Access as GovernanceAcess};
    use dev::QiaraPayloadV116 as Payload;
    use dev::QiaraValidatorsV116::{Self as Validators, Access as ValidatorsAccess};
    use dev::QiaraPerpsOrdersV94::{Self as PerpOrders, Access as PerpOrdersAccess};
    use dev::QiaraPerpsV94::{Self as Perps, Access as PerpAccess};
    use dev::QiaraRanksV102::{Self as Ranks};

    const STORAGE: address = @dev;

    // === ERRORS === //
    const ERROR_NOT_ADMIN: u64 = 1;
    const ERROR_DUPLICATE_EVENT: u64 = 7;
    const ERROR_INVALID_SIGNATURE: u64 = 9;
    const ERROR_INVALID_MESSAGE: u64 = 10;
    const ERROR_NOT_FOUND: u64 = 11;
    const ERROR_CAPS_NOT_PUBLISHED: u64 = 12;
    const ERROR_INVALID_VOTING_POWER: u64 = 13;
    const ERROR_INVALID_TYPE: u64 = 14;
    const ERROR_VALIDATOR_NOT_ACTIVE: u64 = 17;
    const ERROR_HASH_MISMATCH: u64 = 18;

    // === ACCESS & PERMISSIONS === //
    struct Access has store, key, drop {}
    struct Permission has store, key, drop, copy {}

    public fun give_access(s: &signer): Access {
        assert!(signer::address_of(s) == @dev, ERROR_NOT_ADMIN);
        Access {}
    }

    public fun give_permission(_access: &Access): Permission { Permission {} }

    struct Permissions has key, store, drop {
        market: MarketAccess,
        tokens_core: TokensCoreAccess,
        qiara: TokensQiaraAccess,
        tokens_omnichain: TokensOmnichainAccess,
        validators: ValidatorsAccess,
        perps: PerpAccess,
        perps_orders: PerpOrdersAccess,
        shared: SharedAccess,
        governance: GovernanceAcess,
    }

    struct Vote has key, copy, store, drop {
        weight: u128,
        signature: vector<u8>,
    }

    struct MainVotes has key, copy, store, drop {
        votes: Map<String, Vote>,
        data_types: vector<String>,
        data: vector<vector<u8>>,
        raw_payload: vector<u8>,
        total_weight: u128,
        time: u64,
        is_validated: bool,
    }

    struct EventsStore has key {
        main: Table<vector<u8>, MainVotes>,
    }

    /// Upgrade-safe store mapping source_nullifier -> VRF payout_seed.
    struct PayoutSeeds has key {
        seeds: Table<vector<u8>, vector<u8>>,
    }

    fun init_module(admin: &signer) {
        if (!exists<Permissions>(@dev)) {
            move_to(admin, Permissions {
                governance: Governance::give_access(admin),
                qiara: TokensQiara::give_access(admin),
                shared: Shared::give_access(admin),
                perps: Perps::give_access(admin),
                perps_orders: PerpOrders::give_access(admin),
                market: Market::give_access(admin),
                tokens_core: TokensCore::give_access(admin),
                tokens_omnichain: TokensOmnichain::give_access(admin),
                validators: Validators::give_access(admin),
            });
        };
        if (!exists<EventsStore>(@dev)) {
            move_to(admin, EventsStore { main: table::new() });
        };
        if (!exists<PayoutSeeds>(@dev)) {
            move_to(admin, PayoutSeeds { seeds: table::new() });
        };
    }

    /// One-time helper for upgrading existing deployments.
    public entry fun init_payout_seeds(admin: &signer) {
        assert!(signer::address_of(admin) == @dev, ERROR_NOT_ADMIN);
        if (!exists<PayoutSeeds>(@dev)) {
            move_to(admin, PayoutSeeds { seeds: table::new() });
        };
    }

    // === HELPERS === //
    fun is_payout_event(event_type: &String): bool {
        *event_type == utf8(b"Bridge Unstake")
            || *event_type == utf8(b"Modular Withdraw")
            || *event_type == utf8(b"Bridge Borrow")
    }

    fun pool_size(): u64 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraBridge"), utf8(b"COMMITTEE_POOL_SIZE")))
    }

    fun min_unique_validators(): u64 {
        (storage::expect_u8(storage::viewConstant(utf8(b"QiaraBridge"), utf8(b"MINIMUM_UNIQUE_VALIDATORS"))) as u64)
    }

    fun verify_validator_sig(
        validator: String,
        nullifier: vector<u8>,
        raw_payload: vector<u8>,
        signature: vector<u8>,
    ): u128 {
        assert!(nullifier == keccak256(raw_payload), ERROR_HASH_MISMATCH);
        let (registered_evm_addr, is_active, vote_weight, _) = Validators::return_validator_raw(validator);
        assert!(is_active, ERROR_VALIDATOR_NOT_ACTIVE);
        assert!(vector::length(&signature) == 65, ERROR_INVALID_SIGNATURE);

        let eth_prefix = b"\x19Ethereum Signed Message:\n32";
        vector::append(&mut eth_prefix, nullifier);
        let eth_signed_hash = keccak256(eth_prefix);

        let sig_64 = vector::empty<u8>();
        let i = 0;
        while (i < 64) {
            vector::push_back(&mut sig_64, *vector::borrow(&signature, i));
            i = i + 1;
        };
        let v = *vector::borrow(&signature, 64);
        let recovery_id = if (v >= 27) { v - 27 } else { v };

        let recovered_key = secp256k1::ecdsa_recover(eth_signed_hash, recovery_id, &secp256k1::ecdsa_signature_from_bytes(sig_64));
        assert!(option::is_some(&recovered_key), 101);

        let h = keccak256(secp256k1::ecdsa_raw_public_key_to_bytes(option::borrow(&recovered_key)));
        let recovered_evm_addr = vector::empty<u8>();
        let j = 12;
        while (j < 32) {
            vector::push_back(&mut recovered_evm_addr, *vector::borrow(&h, j));
            j = j + 1;
        };
        assert!(recovered_evm_addr == registered_evm_addr, ERROR_INVALID_SIGNATURE);
        (vote_weight as u128)
    }

    fun collect_sigs(votes: &MainVotes): vector<vector<u8>> {
        let collected = vector::empty<vector<u8>>();
        let keys = map::keys(&votes.votes);
        let i = 0;
        while (i < vector::length(&keys)) {
            vector::push_back(&mut collected, map::borrow(&votes.votes, vector::borrow(&keys, i)).signature);
            i = i + 1;
        };
        collected
    }

    // === ENTRY FUNCTIONS === //

    /// Step 2 (payout attestation) — verifies committee using the VRF seed stored under source_nullifier.
    public entry fun register_payout(
        _signer: &signer,
        validator: String,
        event_type: String,
        chain: String,
        source_nullifier: vector<u8>,
        nullifier: vector<u8>,
        raw_payload: vector<u8>,
        signature: vector<u8>,
    ) acquires EventsStore, Permissions, PayoutSeeds {
        let vote_weight = verify_validator_sig(validator, nullifier, raw_payload, signature);
        assert!(vote_weight > 0, ERROR_INVALID_VOTING_POWER);

        let seed = if (exists<PayoutSeeds>(STORAGE) && table::contains(&borrow_global<PayoutSeeds>(STORAGE).seeds, source_nullifier)) {
            *table::borrow(&borrow_global<PayoutSeeds>(STORAGE).seeds, source_nullifier)
        } else {
            Validators::get_epoch_seed()
        };

        let store = borrow_global_mut<EventsStore>(STORAGE);
        let first_seen = if (table::contains(&store.main, nullifier)) {
            table::borrow(&store.main, nullifier).time
        } else { 0 };
        Validators::assert_committee_with_seed_or_fallback(validator, &seed, &nullifier, pool_size(), first_seen);

        let vote = Vote { signature, weight: 1 };
        let cap = borrow_global<Permissions>(STORAGE);
        if (table::contains(&store.main, nullifier)) {
            let votes = table::borrow_mut(&mut store.main, nullifier);
            assert!(!votes.is_validated, ERROR_DUPLICATE_EVENT);
            if (!map::contains_key(&votes.votes, &validator)) {
                map::add(&mut votes.votes, validator, vote);
                votes.total_weight = votes.total_weight + 1;
                Validators::acrue_vote(validator, 1);
                Validators::mark_active(validator, &Validators::give_permission(&cap.validators));
            };
        } else {
            let vote_map = map::new();
            map::add(&mut vote_map, validator, vote);
            table::add(&mut store.main, nullifier, MainVotes {
                votes: vote_map,
                data_types: vector::empty(),
                data: vector::empty(),
                raw_payload,
                total_weight: 1,
                time: timestamp::now_seconds(),
                is_validated: false,
            });
            Validators::acrue_vote(validator, 1);
            Validators::mark_active(validator, &Validators::give_permission(&cap.validators));
        };

        let min_unique = min_unique_validators();
        let votes = table::borrow_mut(&mut store.main, nullifier);
        if (!votes.is_validated && (vector::length(&map::keys(&votes.votes)) as u64) >= min_unique) {
            votes.is_validated = true;
            Event::emit_validation_event(utf8(b"Validated Event"), vector[
                Event::create_data_struct(utf8(b"validator"), utf8(b"string"), bcs::to_bytes(&validator)),
                Event::create_data_struct(utf8(b"event_type"), utf8(b"string"), bcs::to_bytes(&event_type)),
                Event::create_data_struct(utf8(b"consensus_type"), utf8(b"string"), bcs::to_bytes(&utf8(b"crosschain"))),
                Event::create_data_struct(utf8(b"identifier"), utf8(b"vector<u8>"), nullifier),
                Event::create_data_struct(utf8(b"total_weight"), utf8(b"u128"), bcs::to_bytes(&(min_unique as u128))),
                Event::create_data_struct(utf8(b"raw_payload"), utf8(b"vector<u8>"), raw_payload),
                Event::create_data_struct(utf8(b"signatures"), utf8(b"vector<vector<u8>>"), bcs::to_bytes(&collect_sigs(votes))),
                Event::create_data_struct(utf8(b"chain"), utf8(b"string"), bcs::to_bytes(&chain)),
            ]);
        };
    }

    /// Step 1 (request + settlement). Uses #[randomness] so payout committees are true Aptos VRF.
    #[randomness]
    entry fun register_event(
        signer: &signer,
        validator: String,
        type_names: vector<String>,
        payload: vector<vector<u8>>,
        nullifier: vector<u8>,
        raw_payload: vector<u8>,
        signature: vector<u8>,
    ) acquires EventsStore, Permissions, PayoutSeeds {
        let (_, type_raw) = Payload::find_payload_value(utf8(b"consensus_type"), type_names, payload);
        let consensus_type = bcs_stream::deserialize_string(&mut bcs_stream::new(type_raw));
        if (consensus_type == utf8(b"none")) return;

        let vote_weight = verify_validator_sig(validator, nullifier, raw_payload, signature);
        assert!(vote_weight > 0, ERROR_INVALID_VOTING_POWER);

        let (_, event_type_raw) = Payload::find_payload_value(utf8(b"event_type"), type_names, payload);
        let event_type = bcs_stream::deserialize_string(&mut bcs_stream::new(event_type_raw));

        let payout_seed = if (is_payout_event(&event_type)) randomness::bytes(32) else vector::empty<u8>();
        let store = borrow_global_mut<EventsStore>(STORAGE);
        handle_main_event(
            signer,
            validator,
            &mut store.main,
            nullifier,
            raw_payload,
            type_names,
            payload,
            signature,
            event_type,
            consensus_type,
            payout_seed,
        );
    }

    fun handle_main_event(
        signer: &signer,
        validator: String,
        tbl: &mut Table<vector<u8>, MainVotes>,
        nullifier: vector<u8>,
        raw_payload: vector<u8>,
        type_names: vector<String>,
        payload: vector<vector<u8>>,
        signature: vector<u8>,
        event_type: String,
        consensus_type: String,
        payout_seed: vector<u8>,
    ) acquires Permissions, PayoutSeeds {
        let first_seen = if (table::contains(tbl, nullifier)) {
            table::borrow(tbl, nullifier).time
        } else { 0 };
        Validators::assert_committee_or_fallback(validator, &nullifier, pool_size(), first_seen);

        let vote = Vote { signature, weight: 1 };
        let cap = borrow_global<Permissions>(STORAGE);

        if (table::contains(tbl, nullifier)) {
            let votes = table::borrow_mut(tbl, nullifier);
            assert!(!votes.is_validated, ERROR_DUPLICATE_EVENT);
            if (!map::contains_key(&votes.votes, &validator)) {
                map::add(&mut votes.votes, validator, vote);
                votes.total_weight = votes.total_weight + 1;
                Validators::acrue_vote(validator, 1);
                Validators::mark_active(validator, &Validators::give_permission(&cap.validators));

                Event::emit_consensus_vote_event(vector[
                    Event::create_data_struct(utf8(b"validator"), utf8(b"string"), bcs::to_bytes(&validator)),
                    Event::create_data_struct(utf8(b"consensus_type"), utf8(b"string"), bcs::to_bytes(&consensus_type)),
                    Event::create_data_struct(utf8(b"event_type"), utf8(b"string"), bcs::to_bytes(&event_type)),
                    Event::create_data_struct(utf8(b"vote_weight"), utf8(b"u128"), bcs::to_bytes(&1u128)),
                    Event::create_data_struct(utf8(b"identifier"), utf8(b"vector<u8>"), nullifier),
                ]);
            };
        } else {
            let vote_map = map::new();
            map::add(&mut vote_map, validator, vote);
            table::add(tbl, nullifier, MainVotes {
                votes: vote_map,
                data_types: type_names,
                data: payload,
                raw_payload,
                total_weight: 1,
                time: timestamp::now_seconds(),
                is_validated: false,
            });
            Validators::acrue_vote(validator, 1);
            Validators::mark_active(validator, &Validators::give_permission(&cap.validators));

            Event::emit_consensus_register_event(vector[
                Event::create_data_struct(utf8(b"validator"), utf8(b"string"), bcs::to_bytes(&validator)),
                Event::create_data_struct(utf8(b"consensus_type"), utf8(b"string"), bcs::to_bytes(&consensus_type)),
                Event::create_data_struct(utf8(b"event_type"), utf8(b"string"), bcs::to_bytes(&event_type)),
                Event::create_data_struct(utf8(b"vote_weight"), utf8(b"u128"), bcs::to_bytes(&1u128)),
                Event::create_data_struct(utf8(b"identifier"), utf8(b"vector<u8>"), nullifier),
                Event::create_data_struct(utf8(b"type_names"), utf8(b"vector<String>"), bcs::to_bytes(&type_names)),
                Event::create_data_struct(utf8(b"payload"), utf8(b"vector<vector<u8>>"), bcs::to_bytes(&payload)),
                Event::create_data_struct(utf8(b"raw_payload"), utf8(b"vector<u8>"), raw_payload),
            ]);
        };

        let min_unique = min_unique_validators();
        let votes = table::borrow_mut(tbl, nullifier);
        if (!votes.is_validated && (vector::length(&map::keys(&votes.votes)) as u64) >= min_unique) {
            votes.is_validated = true;

            if (event_type == utf8(b"Bridge Deposit")) {
                let (name, _, shared, symbol, chain, provider, amount, rate, rewards, _) = Payload::prepare_bridge_deposit(type_names, payload);
                Validators::acrue_modularity_fee(shared, name);
                TokensCore::c_bridge_to_supra(signer, shared, name, symbol, chain, provider, amount, 0, TokensCore::give_permission(&cap.tokens_core));
                Market::c_bridge_deposit(signer, shared, name, symbol, chain, provider, amount, rate, rewards, Market::give_permission(&cap.market));
            } else if (event_type == utf8(b"Bridge Stake")) {
                let (name, _, shared, symbol, chain, provider, amount, epoch, _) = Payload::prepare_bridge_stake(type_names, payload);
                Validators::acrue_modularity_fee(shared, name);
                TokensCore::c_bridge_to_supra(signer, shared, name, symbol, chain, provider, amount, 0, TokensCore::give_permission(&cap.tokens_core));
                Market::c_bridge_stake(signer, shared, name, symbol, chain, provider, amount, epoch, Market::give_permission(&cap.market));
            } else if (event_type == utf8(b"Bridge Unstake")) {
                let (shared, user, symbol, chain, provider, amount, nonce) = Payload::prepare_modular_unstake(type_names, payload);
                Validators::acrue_modularity_fee(shared, user);
                Market::c_bridge_unstake(signer, shared, user, symbol, chain, provider, amount, (nonce as u64), Market::give_permission(&cap.market));
            } else if (event_type == utf8(b"Bridge Borrow")) {
                let (name, _, shared, symbol, chain, provider, amount, _) = Payload::prepare_bridge_borrow(type_names, payload);
                Validators::acrue_modularity_fee(shared, name);
                Market::c_bridge_borrow(signer, shared, name, symbol, chain, provider, amount, Market::give_permission(&cap.market));
            } else if (event_type == utf8(b"Variable Change")) {
            } else if (event_type == utf8(b"Tokens For Providers") || event_type == utf8(b"Tokens")) {
            } else if (event_type == utf8(b"Validator Change")) {
            } else if (event_type == utf8(b"Modular Qiara Bridge")) {
            } else if (event_type == utf8(b"Modular Withdraw")) {
                let (shared, user, symbol, chain, provider, amount, _) = Payload::prepare_modular_withdraw(type_names, payload);
                Validators::acrue_modularity_fee(shared, user);
                Market::c_bridge_withdraw(signer, shared, user, symbol, chain, provider, amount, Market::give_permission(&cap.market));
            } else if (event_type == utf8(b"Modular Storage Creation")) {
                let (name, user, ref_code, used_ref_code, xp_tax, fee_tax) = Payload::prepare_modular_storage_creation(type_names, payload);
                Shared::p_create_shared_storage(signer, user, name, ref_code, used_ref_code, xp_tax, fee_tax, Shared::give_permission(&cap.shared));
                Validators::acrue_modularity_fee(name, user);
            } else if (event_type == utf8(b"Modular Storage Sub Owner Added")) {
                let (name, user, sub_owner) = Payload::prepare_p_allow_sub_owner(type_names, payload);
                Validators::acrue_modularity_fee(name, user);
                Shared::p_allow_sub_owner(signer, user, name, sub_owner, Shared::give_permission(&cap.shared));
            } else if (event_type == utf8(b"Modular Storage Sub Owner Removed")) {
                let (name, user, sub_owner) = Payload::prepare_p_remove_sub_owner(type_names, payload);
                Validators::acrue_modularity_fee(name, user);
                Shared::p_remove_sub_owner(signer, user, name, sub_owner, Shared::give_permission(&cap.shared));
            } else if (event_type == utf8(b"Modular Storage Used Ref Code Updated")) {
                let (name, user, new_used_ref_code) = Payload::prepare_p_change_used_ref_code(type_names, payload);
                Validators::acrue_modularity_fee(name, user);
                Shared::p_change_used_ref_code(signer, user, name, x"", new_used_ref_code, Shared::give_permission(&cap.shared));
            } else if (event_type == utf8(b"Modular Free XP Claimed")) {
                let (name, user) = Payload::prepare_p_claim_free_xp(type_names, payload);
                Validators::acrue_modularity_fee(name, user);
                Ranks::claim_free_xp(name, user);
            } else if (event_type == utf8(b"Modular Trade")) {
                let (name, user, asset, size, leverage, is_long, reserve_chain, reserve_provider, reserve_token) = Payload::prepare_p_trade(type_names, payload);
                Validators::acrue_modularity_fee(user, name);
                Perps::p_trade(signer, name, user, asset, (size as u256), leverage, is_long, reserve_chain, reserve_provider, reserve_token, Perps::give_permission(&cap.perps));
            } else if (event_type == utf8(b"Modular Reserve Change")) {
                let (name, user, asset, new_reserve_chain, new_reserve_provider, new_reserve_token) = Payload::prepare_p_change_reserve(type_names, payload);
                Validators::acrue_modularity_fee(user, name);
                Perps::p_change_reserve(signer, name, user, asset, new_reserve_chain, new_reserve_provider, new_reserve_token, Perps::give_permission(&cap.perps));
            } else if (event_type == utf8(b"Modular Limit Order Created")) {
                let (name, user, asset, size, desired_price, is_long, leverage, reserve_chain, reserve_provider, reserve_token) = Payload::prepare_p_create_limit_order(type_names, payload);
                Validators::acrue_modularity_fee(user, name);
                PerpOrders::p_create_limit_order(signer, user, name, asset, size, desired_price, is_long, leverage, reserve_chain, reserve_provider, reserve_token, PerpOrders::give_permission(&cap.perps_orders));
            } else if (event_type == utf8(b"Modular TWAP Order Created")) {
                let (name, user, asset, periods, sizes, is_long, leverage, reserve_chain, reserve_provider, reserve_token) = Payload::prepare_p_create_twap_order(type_names, payload);
                Validators::acrue_modularity_fee(user, name);
                PerpOrders::p_create_twap_order(signer, user, name, asset, periods, sizes, is_long, leverage, reserve_chain, reserve_provider, reserve_token, PerpOrders::give_permission(&cap.perps_orders));
            } else if (event_type == utf8(b"Modular Limit Order Deleted")) {
                let (name, user, id) = Payload::prepare_p_remove_limit_order(type_names, payload);
                Validators::acrue_modularity_fee(user, name);
                PerpOrders::p_remove_limit_order(signer, user, name, id, PerpOrders::give_permission(&cap.perps_orders));
            } else if (event_type == utf8(b"Modular TWAP Order Deleted")) {
                let (name, user, id) = Payload::prepare_p_remove_twap_order(type_names, payload);
                Validators::acrue_modularity_fee(user, name);
                PerpOrders::p_remove_twap_order(signer, user, name, id, PerpOrders::give_permission(&cap.perps_orders));
            } else if (event_type == utf8(b"Modular Governance Proposal")) {
                let (user, shared, name, desc, source_code, execution_hash) = Payload::prepare_modular_governance_proposal(type_names, payload);
                Validators::acrue_modularity_fee(shared, user);
                Governance::p_propose(signer, user, shared, name, desc, source_code, execution_hash, Governance::give_permission(&cap.governance));
            } else if (event_type == utf8(b"Modular Governance Vote")) {
                let (user, shared, proposal_id, is_yes) = Payload::prepare_modular_governance_vote(type_names, payload);
                Validators::acrue_modularity_fee(shared, user);
                Governance::p_vote(signer, user, shared, proposal_id, is_yes, Governance::give_permission(&cap.governance));
            } else {
                abort ERROR_INVALID_MESSAGE
            };

            let chain = if (vector::contains(&type_names, &utf8(b"chain"))) {
                let (_, chain_raw) = Payload::find_payload_value(utf8(b"chain"), type_names, payload);
                bcs_stream::deserialize_string(&mut bcs_stream::new(chain_raw))
            } else {
                utf8(b"all")
            };

            let payout_flow = is_payout_event(&event_type);
            let emit_consensus_type = if (payout_flow) { utf8(b"settlement") } else { consensus_type };
            if (payout_flow && exists<PayoutSeeds>(STORAGE)) {
                table::upsert(&mut borrow_global_mut<PayoutSeeds>(STORAGE).seeds, nullifier, payout_seed);
            };

            let event_data = vector[
                Event::create_data_struct(utf8(b"validator"), utf8(b"string"), bcs::to_bytes(&validator)),
                Event::create_data_struct(utf8(b"event_type"), utf8(b"string"), bcs::to_bytes(&event_type)),
                Event::create_data_struct(utf8(b"consensus_type"), utf8(b"string"), bcs::to_bytes(&emit_consensus_type)),
                Event::create_data_struct(utf8(b"identifier"), utf8(b"vector<u8>"), nullifier),
                Event::create_data_struct(utf8(b"total_weight"), utf8(b"u128"), bcs::to_bytes(&(min_unique as u128))),
                Event::create_data_struct(utf8(b"type_names"), utf8(b"vector<String>"), bcs::to_bytes(&type_names)),
                Event::create_data_struct(utf8(b"payload"), utf8(b"vector<vector<u8>>"), bcs::to_bytes(&payload)),
                Event::create_data_struct(utf8(b"raw_payload"), utf8(b"vector<u8>"), raw_payload),
                Event::create_data_struct(utf8(b"signatures"), utf8(b"vector<vector<u8>>"), bcs::to_bytes(&collect_sigs(votes))),
                Event::create_data_struct(utf8(b"chain"), utf8(b"string"), bcs::to_bytes(&chain)),
            ];
            if (payout_flow) {
                vector::push_back(&mut event_data, Event::create_data_struct(utf8(b"payout_seed"), utf8(b"vector<u8>"), payout_seed));
            };
            Event::emit_validation_event(utf8(b"Validated Event"), event_data);
        };
    }

    #[view]
    public fun get_native_event(identifier: vector<u8>): MainVotes acquires EventsStore {
        let store = borrow_global<EventsStore>(@dev);
        assert!(table::contains(&store.main, identifier), ERROR_NOT_FOUND);
        *table::borrow(&store.main, identifier)
    }

    #[view]
    public fun get_payout_seed(source_nullifier: vector<u8>): vector<u8> acquires PayoutSeeds {
        let ps = borrow_global<PayoutSeeds>(@dev);
        assert!(table::contains(&ps.seeds, source_nullifier), ERROR_NOT_FOUND);
        *table::borrow(&ps.seeds, source_nullifier)
    }
}