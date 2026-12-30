module dev::QiaraOracleV19 {
    use std::string::{String, utf8};
    use std::vector;
    use std::bcs;
    use std::signer;
    use aptos_framework::timestamp;
    use aptos_framework::coin::{Self, Coin};
    use aptos_framework::aptos_coin::AptosCoin;
    use aptos_framework::aptos_account;
    use aptos_std::simple_map::{Self as map, SimpleMap as Map};
    use aptos_std::aptos_hash::keccak256;
    use std::table::{Self as table, Table};
    use aptos_framework::randomness;
    use event::QiaraEventV1::{Self as Event};
    use dev::QiaraStorageV26::{Self as storage};
    use dev::QiaraSharedV18::{Self as Shared};

    // === ERRORS === //
    const ERROR_NOT_ADMIN: u64 = 0;
    const ERROR_INVALID_LENGTH: u64 = 1;
    const ERROR_STALE_PRICE: u64 = 2;
    const ERROR_PRICE_NOT_FOUND: u64 = 3;
    const ERROR_ZERO_PRICE: u64 = 4;

    // === CONSTANTS === //
    const ORACLE_DECIMALS: u8 = 8;
    const PERCENT_DENOMINATOR: u128 = 100_000_000; // 1_000_000 = 1%


    // === ACCESS & PERMISSIONS === //
    struct Access has store, key, drop {}
    struct Permission has copy, drop, store {}

    public fun give_access(s: &signer): Access {
        assert!(signer::address_of(s) == @dev, ERROR_NOT_ADMIN);
        Access {}
    }

    public fun give_permission(_access: &Access): Permission {
        Permission {}
    }

    // === STRUCTS === //

    struct OracleRoundSeeds has key {
        seeds: Table<u64, vector<u8>>,
    }

    struct OracleSeed has key {
        epoch_seed: vector<u8>,
    }

    struct RoundSubmission has store, drop, copy {
        validator: String,
        price: u128,
    }

    struct PriceStore has key, store, drop, copy {
        price: u128,
        publish_time: u64,
        round_id: u64,
        request_time: u64,
        settled: bool,
        rewards_left: u64,
        submissions: vector<RoundSubmission>,
    }

    struct PendingRoundView has drop, copy {
        round_id: u64,
        symbol: String,
        request_time: u64,
        validators: vector<String>,
    }

    struct Prices has key {
        prices: Map<String, PriceStore>,
        active_validators: vector<String>,
        next_round_id: u64,
        fee_escrow: Coin<AptosCoin>,
    }

    struct OracleConfig has copy, drop, store {
        required_quorum: u64,
        max_price_age_secs: u64,
        max_price_divergence_drift: u64,
        committee_pool_size: u64,
    }

    // === INIT === //
    fun init_module(admin: &signer) {
        assert!(signer::address_of(admin) == @dev, ERROR_NOT_ADMIN);
        if (!exists<OracleSeed>(@dev)) move_to(admin, OracleSeed { epoch_seed: keccak256(b"initial_seed") });
        if (!exists<OracleRoundSeeds>(@dev)) move_to(admin, OracleRoundSeeds { seeds: table::new() });
        if (!exists<Prices>(@dev)) {
            move_to(admin, Prices {
                prices: map::new(),
                active_validators: vector::empty(),
                next_round_id: 1,
                fee_escrow: coin::zero<AptosCoin>(),
            });
        };
    }

public fun sync_epoch_seed(seed: vector<u8>, _perm: &Permission) acquires OracleSeed {
        assert!(exists<OracleSeed>(@dev), ERROR_NOT_ADMIN);
        borrow_global_mut<OracleSeed>(@dev).epoch_seed = seed;
    }

    fun read_u64_le(b: &vector<u8>): u64 {
        let res: u64 = 0;
        let i: u8 = 0;
        while (i < 8) {
            res = res | ((*vector::borrow(b, (i as u64)) as u64) << (i * 8));
            i = i + 1;
        };
        res
    }

    fun select_oracle_committee(seed: &vector<u8>, round_id: u64, total: u64, size: u64): vector<u64> {
        let eff = if (total < size) total else size;
        let out = vector::empty<u64>();
        let base_in = *seed;
        vector::append(&mut base_in, bcs::to_bytes(&round_id));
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

    // === DYNAMIC STORAGE READERS === //
    inline fun get_required_quorum(): u64 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraOracle"), utf8(b"REQUIRED_QUORUM")))
    }

    inline fun get_oracle_pull_request_fee(): u64 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraOracle"), utf8(b"ORACLE_PULL_REQUEST_APTOS_FEE")))
    }

    inline fun get_max_price_age_secs(): u64 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraOracle"), utf8(b"MAX_PRICE_AGE_SECS")))
    }

    inline fun get_max_divergence(): u128 {
        (storage::expect_u64(storage::viewConstant(utf8(b"QiaraOracle"), utf8(b"MAX_PRICE_DIVERGENCE_DRIFT"))) as u128)
    }

    inline fun get_committee_pool_size(): u64 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraOracle"), utf8(b"COMMITTEE_POOL_SIZE")))
    }

inline fun get_backend_address_fee_excepted(): address {
    // 🟢 Use expect_address_padded instead of expect_address or expect_string
    storage::expect_address_padded(
        storage::viewConstant(utf8(b"QiaraOracle"), utf8(b"BACKEND_ADDRESS_FEE_EXCEPTED"))
    )
}

    #[view]
    public fun get_oracle_config(): OracleConfig {
        OracleConfig {
            required_quorum: get_required_quorum(),
            max_price_age_secs: get_max_price_age_secs(),
            max_price_divergence_drift: (get_max_divergence() as u64),
            committee_pool_size: get_committee_pool_size(),
        }
    }

    // === VALIDATOR SYNC === //
    public fun sync_active_validators(new_validators: vector<String>, _perm: &Permission) acquires Prices {
        borrow_global_mut<Prices>(@dev).active_validators = new_validators;
    }

    #[view]
    public fun return_active_validators(): vector<String> acquires Prices {
        if (!exists<Prices>(@dev)) return vector::empty();
        borrow_global<Prices>(@dev).active_validators
    }

#[view]
    public fun get_oracle_round_committee(round_id: u64): (vector<u8>, vector<String>) acquires Prices, OracleSeed, OracleRoundSeeds {
        let active = &borrow_global<Prices>(@dev).active_validators;
        let total = vector::length(active);
        let seed = if (exists<OracleRoundSeeds>(@dev) && table::contains(&borrow_global<OracleRoundSeeds>(@dev).seeds, round_id)) {
            *table::borrow(&borrow_global<OracleRoundSeeds>(@dev).seeds, round_id)
        } else if (exists<OracleSeed>(@dev)) {
            borrow_global<OracleSeed>(@dev).epoch_seed
        } else {
            keccak256(b"initial_seed")
        };
        let out = vector::empty<String>();
        if (total == 0) return (seed, out);
        let idxs = select_oracle_committee(&seed, round_id, total, get_committee_pool_size());
        let i = 0;
        while (i < vector::length(&idxs)) {
            vector::push_back(&mut out, *vector::borrow(active, *vector::borrow(&idxs, i)));
            i = i + 1;
        };
        (seed, out)
    }

    // === 1. REQUEST PULL ROUND === //
    #[randomness]
    entry fun request_price_pull(caller: &signer, symbols: vector<String>) acquires Prices, OracleRoundSeeds {
        let state = borrow_global_mut<Prices>(@dev);
        let now = timestamp::now_seconds();
        let max_age = get_max_price_age_secs();
        let required_quorum = get_required_quorum();

        let round_id = state.next_round_id;
        let needed = vector::empty<String>();
        let len = vector::length(&symbols);
        let i = 0;

        while (i < len) {
            let sym = *vector::borrow(&symbols, i);
            if (!map::contains_key(&state.prices, &sym)) {
                map::upsert(&mut state.prices, sym, PriceStore {
                    price: 0, publish_time: 0, round_id: 0, request_time: 0,
                    settled: true, rewards_left: 0, submissions: vector::empty(),
                });
            };
            let store = map::borrow_mut(&mut state.prices, &sym);
            let expired = !store.settled && now > store.request_time + max_age;
            if ((store.settled || expired) && now >= store.request_time && now >= store.publish_time && !vector::contains(&needed, &sym)) {
                store.round_id = round_id;
                store.request_time = now;
                store.settled = false;
                store.rewards_left = required_quorum;
                store.submissions = vector::empty();
                vector::push_back(&mut needed, sym);
            };
            i = i + 1;
        };

        let needed_len = vector::length(&needed);
        if (needed_len == 0) return;

        state.next_round_id = round_id + 1;

        if (get_backend_address_fee_excepted() != signer::address_of(caller)) {
            let total_fee = get_oracle_pull_request_fee() * required_quorum * needed_len;
            if (total_fee > 0) {
                coin::merge(&mut state.fee_escrow, coin::withdraw<AptosCoin>(caller, total_fee));
            };
        };

        let round_seed = randomness::bytes(32);
        if (exists<OracleRoundSeeds>(@dev)) {
            table::upsert(&mut borrow_global_mut<OracleRoundSeeds>(@dev).seeds, round_id, round_seed);
        };

        Event::emit_oracle_event(utf8(b"Price Pull Request"), vector[
            Event::create_data_struct(utf8(b"round_id"), utf8(b"u64"), bcs::to_bytes(&round_id)),
            Event::create_data_struct(utf8(b"symbols"), utf8(b"vector<string>"), bcs::to_bytes(&needed)),
            Event::create_data_struct(utf8(b"request_time"), utf8(b"u64"), bcs::to_bytes(&now)),
            Event::create_data_struct(utf8(b"epoch_seed"), utf8(b"vector<u8>"), round_seed),
        ]);
    }

    // === 2. VALIDATOR ROUND SUBMISSION === //
    public entry fun batch_submit_pull_prices(caller: &signer,validator_shared: String,symbols: vector<String>,prices_vec: vector<u128>,round_id: u64,) acquires Prices, OracleSeed, OracleRoundSeeds {
        let total = vector::length(&symbols);
        assert!(total == vector::length(&prices_vec), ERROR_INVALID_LENGTH);

        let i = 0;
        let settled_count: u64 = 0;
        let error_count: u64 = 0;

        while (i < total) {
            let sym = *vector::borrow(&symbols, i);
            let p = *vector::borrow(&prices_vec, i);
            let (settled, is_error) = submit_pull_price_internal(caller, validator_shared, sym, p, round_id);
            if (settled) settled_count = settled_count + 1;
            if (is_error) error_count = error_count + 1;
            i = i + 1;
        };

        if (settled_count > 0) {
            emit_round_settled(round_id, settled_count, error_count, total);
        };
    }

    fun submit_pull_price_internal(caller: &signer,validator_shared: String,symbol: String,price: u128,round_id: u64,): (bool, bool) acquires Prices, OracleSeed, OracleRoundSeeds {
        if (!exists<Prices>(@dev)) {
            emit_oracle_error(&symbol, round_id, utf8(b"Not Initialized"));
            return (false, true)
        };
        if (price == 0) {
            emit_oracle_error(&symbol, round_id, utf8(b"Price Cannot Be Zero"));
            return (false, true)
        };

        let caller_addr = signer::address_of(caller);
        Shared::assert_is_owner(bcs::to_bytes(&caller_addr), validator_shared);

        let max_age = get_max_price_age_secs();
        let committee_size = get_committee_pool_size();
        let required_quorum = get_required_quorum();
        let max_divergence = get_max_divergence();
        let now = timestamp::now_seconds();

        let state = borrow_global_mut<Prices>(@dev);
        let total_val = vector::length(&state.active_validators);
        if (total_val < required_quorum) {
            emit_oracle_error(&symbol, round_id, utf8(b"Insufficient Active Validators"));
            return (false, true)
        };
let seed = if (exists<OracleRoundSeeds>(@dev) && table::contains(&borrow_global<OracleRoundSeeds>(@dev).seeds, round_id)) {
            *table::borrow(&borrow_global<OracleRoundSeeds>(@dev).seeds, round_id)
        } else if (exists<OracleSeed>(@dev)) {
            borrow_global<OracleSeed>(@dev).epoch_seed
        } else {
            keccak256(b"initial_seed")
        };

        let (found_idx, my_idx) = vector::index_of(&state.active_validators, &validator_shared);
        let picked = select_oracle_committee(&seed, round_id, total_val, committee_size);
        let is_in_committee = found_idx && vector::contains(&picked, &my_idx);

        if (!map::contains_key(&state.prices, &symbol)) {
            emit_oracle_error(&symbol, round_id, utf8(b"Unknown Round"));
            return (false, true)
        };
        let store = map::borrow_mut(&mut state.prices, &symbol);
        if (!is_in_committee && !(found_idx && now >= store.request_time + (max_age / 2))) {
            emit_oracle_error(&symbol, round_id, utf8(b"Not In Committee"));
            return (false, true)
        };

        if (store.settled) {
            return (false, false)
        };
        if (now > store.request_time + max_age) {
            emit_oracle_error(&symbol, round_id, utf8(b"Request Expired"));
            return (false, true)
        };

        let sub_len = vector::length(&store.submissions);
        let i = 0;
        while (i < sub_len) {
            if (vector::borrow(&store.submissions, i).validator == validator_shared) {
                emit_oracle_error(&symbol, round_id, utf8(b"Already Submitted"));
                return (false, true)
            };
            i = i + 1;
        };

        vector::push_back(&mut store.submissions, RoundSubmission { validator: validator_shared, price });
        sub_len = sub_len + 1;

        if (store.rewards_left > 0 && coin::value(&state.fee_escrow) >= get_oracle_pull_request_fee()) {
            store.rewards_left = store.rewards_left - 1;
            aptos_account::deposit_coins(caller_addr, coin::extract(&mut state.fee_escrow, get_oracle_pull_request_fee()));
        };

        if (sub_len >= required_quorum) {
            let prices_vec = vector::empty<u128>();
            let k = 0;
            while (k < sub_len) {
                vector::push_back(&mut prices_vec, vector::borrow(&store.submissions, k).price);
                k = k + 1;
            };

            sort_prices(&mut prices_vec);
            let median = *vector::borrow(&prices_vec, sub_len / 2);

            // Count submissions agreeing within max_divergence of median (tolerates a minority outlier)
            let valid_count: u64 = 0;
            let j = 0;
            while (j < sub_len) {
                if (calculate_divergence(*vector::borrow(&prices_vec, j), median) <= max_divergence) {
                    valid_count = valid_count + 1;
                };
                j = j + 1;
            };

            if (valid_count < required_quorum) {
                emit_oracle_error(&symbol, round_id, utf8(b"Price Divergence Too High"));
                return (false, true)
            };

            let old_price = store.price;
            store.price = median;
            store.publish_time = now;
            store.settled = true;
            store.rewards_left = 0;
            store.submissions = vector::empty();

            emit_price_change(&symbol, old_price, median, now);
            return (true, false)
        };

        (false, false)
    }

public fun settle_median_price(
        symbol: String,
        prices_vec: vector<u128>,
        min_valid: u64,
        _perm: &Permission,
    ): bool acquires Prices {
        let len = vector::length(&prices_vec);
        if (len == 0 || len < min_valid) return false;

        let state = borrow_global_mut<Prices>(@dev);
        let now = timestamp::now_seconds();
        let max_divergence = get_max_divergence();

        sort_prices(&mut prices_vec);
        let median = *vector::borrow(&prices_vec, len / 2);
        if (median == 0) return false;

        let valid_count: u64 = 0;
        let j = 0;
        while (j < len) {
            if (calculate_divergence(*vector::borrow(&prices_vec, j), median) <= max_divergence) {
                valid_count = valid_count + 1;
            };
            j = j + 1;
        };
        if (valid_count < min_valid) {
            emit_oracle_error(&symbol, 0, utf8(b"Price Divergence Too High"));
            return false
        };

        if (!map::contains_key(&state.prices, &symbol)) {
            map::add(&mut state.prices, symbol, PriceStore {
                price: median,
                publish_time: now,
                round_id: 0,
                request_time: 0,
                settled: true,
                rewards_left: 0,
                submissions: vector::empty(),
            });
            emit_price_change(&symbol, 0, median, now);
        } else {
            let store = map::borrow_mut(&mut state.prices, &symbol);
            let old_price = store.price;
            store.price = median;
            store.publish_time = now;
            store.settled = true;
            store.rewards_left = 0;
            store.submissions = vector::empty();
            emit_price_change(&symbol, old_price, median, now);
        };
        true
    }
    // === INITIAL PRICE SETTER === //
    /// Seeds the price for an asset (e.g. when registering a new token).
    /// Creates the PriceStore if missing and overwrites the price otherwise.
    /// Resets round state so a pending pull round for this symbol can't
    /// settle over the seeded value in an inconsistent state.
    public fun set_initial_price(symbol: String, price: u128, _perm: &Permission) acquires Prices {
        assert!(price > 0, ERROR_ZERO_PRICE);
        let state = borrow_global_mut<Prices>(@dev);
        let now = timestamp::now_seconds();

        if (!map::contains_key(&state.prices, &symbol)) {
            map::add(&mut state.prices, symbol, PriceStore {
                price,
                publish_time: now,
                round_id: 0,
                request_time: 0,
                settled: true,
                rewards_left: 0,
                submissions: vector::empty(),
            });
            emit_price_change(&symbol, 0, price, now);
        } else {
            let store = map::borrow_mut(&mut state.prices, &symbol);
            let old_price = store.price;
            store.price = price;
            store.publish_time = now;
            store.settled = true;
            store.rewards_left = 0;
            store.submissions = vector::empty();
            emit_price_change(&symbol, old_price, price, now);
        };
    }

    // === EVENT EMITTERS & HELPERS === //
    fun emit_round_settled(round_id: u64, settled_oracles: u64, error_count: u64, total_submitted: u64) {
        let data = vector[
            Event::create_data_struct(utf8(b"round_id"), utf8(b"u64"), bcs::to_bytes(&round_id)),
            Event::create_data_struct(utf8(b"settled_oracles"), utf8(b"u64"), bcs::to_bytes(&settled_oracles)),
            Event::create_data_struct(utf8(b"error_count"), utf8(b"u64"), bcs::to_bytes(&error_count)),
            Event::create_data_struct(utf8(b"total_submitted"), utf8(b"u64"), bcs::to_bytes(&total_submitted)),
        ];
        Event::emit_oracle_event(utf8(b"Round Settled"), data);
    }

    fun emit_price_change(symbol: &String, previous_price: u128, price: u128, publish_time: u64) {
        let data = vector[
            Event::create_data_struct(utf8(b"symbol"), utf8(b"string"), bcs::to_bytes(symbol)),
            Event::create_data_struct(utf8(b"previous_price"), utf8(b"u128"), bcs::to_bytes(&previous_price)),
            Event::create_data_struct(utf8(b"price"), utf8(b"u128"), bcs::to_bytes(&price)),
            Event::create_data_struct(utf8(b"publish_time"), utf8(b"u64"), bcs::to_bytes(&publish_time)),
        ];
        Event::emit_oracle_event(utf8(b"Price Change"), data);
    }

    fun emit_oracle_error(symbol: &String, round_id: u64, reason: String) {
        let data = vector[
            Event::create_data_struct(utf8(b"symbol"), utf8(b"string"), bcs::to_bytes(symbol)),
            Event::create_data_struct(utf8(b"round_id"), utf8(b"u64"), bcs::to_bytes(&round_id)),
            Event::create_data_struct(utf8(b"reason"), utf8(b"string"), bcs::to_bytes(&reason)),
        ];
        Event::emit_oracle_event(utf8(b"Oracle Error"), data);
    }

    fun sort_prices(prices: &mut vector<u128>) {
        let len = vector::length(prices);
        let i = 1;
        while (i < len) {
            let j = i;
            while (j > 0 && *vector::borrow(prices, j - 1) > *vector::borrow(prices, j)) {
                vector::swap(prices, j - 1, j);
                j = j - 1;
            };
            i = i + 1;
        };
    }

    inline fun calculate_divergence(val: u128, target: u128): u128 {let diff = if (val > target) val - target else target - val;(diff * PERCENT_DENOMINATOR) / target}

    // === VIEWS === //
    #[view]
    public fun get_pending_pull_rounds(): vector<PendingRoundView> acquires Prices {
        if (!exists<Prices>(@dev)) return vector::empty();
        let state = borrow_global<Prices>(@dev);
        let now = timestamp::now_seconds();
        let max_age = get_max_price_age_secs();
        let keys = map::keys(&state.prices);
        let out = vector::empty<PendingRoundView>();
        let i = 0;
        let len = vector::length(&keys);
        while (i < len) {
            let sym = *vector::borrow(&keys, i);
            let store = map::borrow(&state.prices, &sym);
            if (!store.settled && now <= store.request_time + max_age) {
                let vals = vector::empty<String>();
                let j = 0;
                let slen = vector::length(&store.submissions);
                while (j < slen) {
                    vector::push_back(&mut vals, vector::borrow(&store.submissions, j).validator);
                    j = j + 1;
                };
                vector::push_back(&mut out, PendingRoundView {
                    round_id: store.round_id,
                    symbol: sym,
                    request_time: store.request_time,
                    validators: vals,
                });
            };
            i = i + 1;
        };
        out
    }

    #[view]
    public fun is_round_settled(round_id: u64, symbol: String): bool acquires Prices {
        if (!exists<Prices>(@dev)) return false;
        let prices = &borrow_global<Prices>(@dev).prices;
        if (!map::contains_key(prices, &symbol)) return false;
        let store = map::borrow(prices, &symbol);
        (store.round_id > round_id) || (store.round_id == round_id && store.settled)
    }

    #[view]
    public fun get_fresh_price(name: String): u128 acquires Prices {
        let max_age = get_max_price_age_secs();
        let state = borrow_global<Prices>(@dev);
        assert!(map::contains_key(&state.prices, &name), ERROR_PRICE_NOT_FOUND);
        let store = map::borrow(&state.prices, &name);
        assert!(store.price > 0 && timestamp::now_seconds() <= store.publish_time + max_age, ERROR_STALE_PRICE);
        store.price
    }

    #[view]
    public fun viewPrice(name: String): u256 acquires Prices {
        if (!exists<Prices>(@dev)) return 0;
        let prices = &borrow_global<Prices>(@dev).prices;
        if (!map::contains_key(prices, &name)) return 0;
        (map::borrow(prices, &name).price as u256)
    }

    #[view]
    public fun viewPrices(names: vector<String>): vector<u256> acquires Prices {
        let len = vector::length(&names);
        let results = vector::empty<u256>();
        let i = 0;
        while (i < len) {
            vector::push_back(&mut results, viewPrice(*vector::borrow(&names, i)));
            i = i + 1;
        };
        results
    }

    #[view]
    public fun viewPriceWithDecimals(name: String): (u256, u64) acquires Prices {
        (viewPrice(name), (ORACLE_DECIMALS as u64))
    }

    #[view]
    public fun get_price(symbol: String): PriceStore acquires Prices {
        if (!exists<Prices>(@dev) || symbol == utf8(b"")) {
            return PriceStore { price: 0, publish_time: 0, round_id: 0, request_time: 0, settled: false, rewards_left: 0, submissions: vector::empty() }
        };
        let prices = &borrow_global<Prices>(@dev).prices;
        if (!map::contains_key(prices, &symbol)) {
            PriceStore { price: 0, publish_time: 0, round_id: 0, request_time: 0, settled: false, rewards_left: 0, submissions: vector::empty() }
        } else {
            *map::borrow(prices, &symbol)
        }
    }

    #[view]
    public fun get_raw_price(symbol: String): (u64, u64) acquires Prices {
        let store = get_price(symbol);
        ((store.price as u64), (ORACLE_DECIMALS as u64))
    }

    #[view]
    public fun convert_to_usd(name: String, size: u256): u256 acquires Prices {
        (viewPrice(name) * size) / 100_000_000
    }

    #[view]
    public fun convert_to_token(name: String, usd: u256): u256 acquires Prices {
        let price = viewPrice(name);
        if (price == 0) return 0;
        (usd * 100_000_000) / price
    }

    #[view]
    public fun existsPrice(name: String): bool acquires Prices {
        if (!exists<Prices>(@dev)) return false;
        map::contains_key(&borrow_global<Prices>(@dev).prices, &name)
    }
}