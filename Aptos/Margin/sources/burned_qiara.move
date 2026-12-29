module dev::QiaraBurnedQiaraV101 {
    use std::signer;
    use std::vector;
    use std::bcs;
    use std::timestamp;
    use std::table::{Self, Table};
    use std::string::{String, utf8};
    use aptos_std::smart_table::{Self, SmartTable};
    use aptos_std::string_utils;
    use aptos_framework::fungible_asset::{Self, FungibleAsset, FungibleStore};
    use aptos_framework::object::{Self, Object, ExtendRef};

    use dev::QiaraSharedV18::{Self as Shared, Access as SharedAccess};
    use dev::QiaraTokensCoreV101::{Self as TokensCore, Access as TokensCoreAccess};
    use dev::QiaraTokensQiaraV101::{Self as TokensQiara, Access as TokensQiaraAccess};
    use dev::QiaraStorageV26::{Self as storage};
    use dev::QiaraRanksV101::{Self as Ranks};

    use event::QiaraEventV1::{Self as Event};

// === CONSTANTS === //
    const ADMIN: address = @dev;
    const PRECISION: u64 = 1_000_000;          // 6 decimals for reward rate
    const SECONDS_PER_YEAR: u64 = 31_536_000;   // 365 * 24 * 60 * 60
    const INDEX_SCALE: u256 = 1_000_000_000_000_000_000; // 1e18

// === ERRORS === //
    const ERROR_NOT_ADMIN: u64 = 1;
    const ERROR_NOT_AUTHORIZED_FOR_CLAIMING: u64 = 2;
    const ERROR_ZERO_AMOUNT: u64 = 3;

// === ACCESS === //
    struct Access has store, key, drop {}
    struct Permission has copy, key, drop {}

    public fun give_access(s: &signer): Access {
        assert!(signer::address_of(s) == ADMIN, ERROR_NOT_ADMIN);
        Access {}
    }

    public fun give_permission(_access: &Access): Permission {
        Permission {}
    }

// === STRUCTS === //

    struct FeePool has key {
        total_weight: u256,                      // Total burned Qiara earning protocol fees
        extend_ref: ExtendRef,                   // Owns per-token fee FungibleStores
        tokens: vector<String>,                  // List of tokens that have received fees
        stores: Table<String, Object<FungibleStore>>,
        undistributed: Table<String, u256>,      // Fees received while total_weight == 0
        total_collected: Table<String, u256>,    // Cumulative fees collected per token (for APY stats)
        index: Table<String, u256>,              // Fee per 1 burned Qiara unit, scaled 1e18, per token
    }

    struct FeePoolTokenView has copy, drop {
        token: String,
        total_pool_collected: u256,
        pool_index: u256,
    }

    struct UserFee has store {
        weight: u256,
        pending: Table<String, u256>,            // Unclaimed accrued token fees (raw token units)
        checkpoint: Table<String, u256>,         // Per-token index snapshot
    }

    struct UserFeeView has copy, drop {
        token: String,
        claimable_amount: u64,
        total_pool_collected: u256,
        pool_index: u256,
    }

    /// Tracks per-user QIARA inflation claim state
    struct UserClaimState has copy, drop, store {
        last_claim_timestamp: u64,
    }

    struct UserBurnSummary has copy, drop {
        burned_amount: u64,
        last_claim_timestamp: u64,
    }

    struct BurnedQiara has key {
        tracked_amounts: SmartTable<String, u64>,
        user_claims: SmartTable<String, UserClaimState>,
        user_fees: Table<String, UserFee>,
    }

    struct Permissions has key {
        tokens_qiara: TokensQiaraAccess,
        token_core: TokensCoreAccess,
        shared: SharedAccess,
    }

// === INIT === //

    fun init_module(admin: &signer) {
        if (!exists<Permissions>(ADMIN)) {
            move_to(admin, Permissions {
                tokens_qiara: TokensQiara::give_access(admin),
                shared: Shared::give_access(admin),
                token_core: TokensCore::give_access(admin),
            });
        };

        if (!exists<BurnedQiara>(ADMIN)) {
            move_to(admin, BurnedQiara {
                tracked_amounts: smart_table::new<String, u64>(),
                user_claims: smart_table::new<String, UserClaimState>(),
                user_fees: table::new<String, UserFee>(),
            });
        };

        init_fee_pool_internal(admin);
    }

    /// Safe one-time initializer if upgrading an existing deployment where init_module already ran
    public entry fun init_fee_pool(admin: &signer) {
        assert!(signer::address_of(admin) == ADMIN, ERROR_NOT_ADMIN);
        init_fee_pool_internal(admin);
    }

    fun init_fee_pool_internal(admin: &signer) {
        if (!exists<FeePool>(ADMIN)) {
            let constructor_ref = object::create_named_object(admin, b"QiaraBurnedQiaraV101::FeePool");
            let extend_ref = object::generate_extend_ref(&constructor_ref);
            move_to(admin, FeePool {
                total_weight: 0,
                extend_ref,
                tokens: vector::empty<String>(),
                stores: table::new<String, Object<FungibleStore>>(),
                undistributed: table::new<String, u256>(),
                total_collected: table::new<String, u256>(),
                index: table::new<String, u256>(),
            });
        };
    }

// === INTERNAL HELPERS === //

    fun non_user_storage_helper<T: key>(s: &signer, obj: &Object<T>): String {
        let storage_address_bytes = string_utils::to_string(&object::object_address(obj));
        if (!Shared::assert_shared_storage(storage_address_bytes)) {
            Shared::create_non_user_shared_storage(s, storage_address_bytes);
        };
        storage_address_bytes
    }

    fun ensure_fee_token_entry(pool: &mut FeePool, token: String) {
        if (!table::contains(&pool.stores, token)) {
            let pool_signer = object::generate_signer_for_extending(&pool.extend_ref);
            let store_ref = object::create_object_from_account(&pool_signer);
            let store = fungible_asset::create_store(&store_ref, TokensCore::get_metadata(token));

            table::add(&mut pool.stores, token, store);
            table::add(&mut pool.undistributed, token, 0);
            table::add(&mut pool.total_collected, token, 0);
            table::add(&mut pool.index, token, 0);
            vector::push_back(&mut pool.tokens, token);
        };
    }

    fun ensure_user_fee_entry(burn_qiara: &mut BurnedQiara, shared: String) {
        if (!table::contains(&burn_qiara.user_fees, shared)) {
            table::add(&mut burn_qiara.user_fees, shared, UserFee {
                weight: 0,
                pending: table::new<String, u256>(),
                checkpoint: table::new<String, u256>(),
            });
        };
    }

    /// Accrues any earned fees into user_fee.pending and advances user_fee.checkpoint to pool.index
    fun accrue_user_fee_state(pool: &FeePool, user_fee: &mut UserFee) {
        let len = vector::length(&pool.tokens);
        let i = 0;
        while (i < len) {
            let token = *vector::borrow(&pool.tokens, i);
            let global_idx = *table::borrow(&pool.index, token);
            let user_idx = if (table::contains(&user_fee.checkpoint, token)) {
                *table::borrow(&user_fee.checkpoint, token)
            } else {
                0
            };

            if (user_fee.weight > 0 && global_idx > user_idx) {
                let earned = (user_fee.weight * (global_idx - user_idx)) / INDEX_SCALE;
                if (earned > 0) {
                    if (table::contains(&user_fee.pending, token)) {
                        let p = table::borrow_mut(&mut user_fee.pending, token);
                        *p = *p + earned;
                    } else {
                        table::add(&mut user_fee.pending, token, earned);
                    };
                };
            };

            if (table::contains(&user_fee.checkpoint, token)) {
                let cp = table::borrow_mut(&mut user_fee.checkpoint, token);
                *cp = global_idx;
            } else {
                table::add(&mut user_fee.checkpoint, token, global_idx);
            };

            i = i + 1;
        };
    }

// === PERMISSIONED FEE INGESTION (CALLED BY VAULTS / MARKET) === //

    /// Receives real TokensCore fees from vaults/withdrawals and distributes them across burned Qiara holders
    public fun add_fee(signer: &signer,token: String,chain: String,fa: FungibleAsset,_cap: Permission) acquires FeePool {
        let amount_u64 = fungible_asset::amount(&fa);
        if (amount_u64 == 0) {
            fungible_asset::destroy_zero(fa);
            return
        };

        let pool = borrow_global_mut<FeePool>(ADMIN);
        ensure_fee_token_entry(pool, token);

        let store = *table::borrow(&pool.stores, token);
        let storage_address_string = non_user_storage_helper(signer, &store);
        TokensCore::deposit(storage_address_string, store, fa, chain);

        let amount_u256 = (amount_u64 as u256);
        let col = table::borrow_mut(&mut pool.total_collected, token);
        *col = *col + amount_u256;

        if (pool.total_weight == 0) {
            let undist = table::borrow_mut(&mut pool.undistributed, token);
            *undist = *undist + amount_u256;
        } else {
            let undist_ref = table::borrow_mut(&mut pool.undistributed, token);
            let distributable = amount_u256 + *undist_ref;
            *undist_ref = 0;

            let delta_idx = (distributable * INDEX_SCALE) / pool.total_weight;
            let idx_ref = table::borrow_mut(&mut pool.index, token);
            *idx_ref = *idx_ref + delta_idx;
        };

        let data = vector[
            Event::create_data_struct(utf8(b"token"), utf8(b"string"), bcs::to_bytes(&token)),
            Event::create_data_struct(utf8(b"chain"), utf8(b"string"), bcs::to_bytes(&chain)),
            Event::create_data_struct(utf8(b"fee_amount"), utf8(b"u64"), bcs::to_bytes(&amount_u64)),
            Event::create_data_struct(utf8(b"total_weight"), utf8(b"u256"), bcs::to_bytes(&pool.total_weight)),
            Event::create_data_struct(utf8(b"fee_index"), utf8(b"u256"), bcs::to_bytes(table::borrow(&pool.index, token))),
        ];
        Event::emit_qiara_shared_stats(data);
    }

// === ENTRY FUNCTIONS === //

    /// Burns canonical QIARA directly from the user's primary store, credits their 'shared' identity,
    /// activates fee-sharing weight in FeePool, and mints internal 'Burned Qiara' receipt tokens.
    public entry fun deposit_and_burn_qiara(sender: &signer,shared: String,amount: u64) acquires BurnedQiara, FeePool, Permissions {
        assert!(amount > 0, ERROR_ZERO_AMOUNT);
        let sender_addr = signer::address_of(sender);
        Shared::assert_is_sub_owner(shared, bcs::to_bytes(&sender_addr));

        // 1. Settle any pending QIARA inflation rewards accrued prior to this new burn
        claim_rewards(sender, shared);

        // 2. Burn canonical QIARA directly from user's primary fungible store
        let perms = borrow_global<Permissions>(ADMIN);
        let qiara_perm = TokensQiara::give_permission(&perms.tokens_qiara);
        TokensQiara::burn_from_user(sender_addr, amount, &qiara_perm);

        // 3. Record burned amount and update FeePool weight (settling prior fees first)
        let burn_qiara = borrow_global_mut<BurnedQiara>(ADMIN);
        if (smart_table::contains(&burn_qiara.tracked_amounts, shared)) {
            let current_amount = smart_table::borrow_mut(&mut burn_qiara.tracked_amounts, shared);
            *current_amount = *current_amount + amount;
        } else {
            smart_table::add(&mut burn_qiara.tracked_amounts, shared, amount);
        };

        let pool = borrow_global_mut<FeePool>(ADMIN);
        ensure_user_fee_entry(burn_qiara, shared);
        let user_fee = table::borrow_mut(&mut burn_qiara.user_fees, shared);
        accrue_user_fee_state(pool, user_fee);

        let weight_add = (amount as u256);
        user_fee.weight = user_fee.weight + weight_add;
        pool.total_weight = pool.total_weight + weight_add;

        // 4. Mint internal 'Burned Qiara' receipt token into shared storage for Ranks / Margin
        let shared_perm = Shared::give_permission(&perms.shared);
        let obj = Shared::ensure_shared_fungible_storage(
            shared,
            TokensCore::get_metadata(utf8(b"Burned Qiara")),
            shared_perm
        );

        let core_perm = TokensCore::give_permission(&perms.token_core);
        let new_fa = TokensCore::mint(
            utf8(b"Burned Qiara"),
            utf8(b"Aptos"),
            amount,
            core_perm
        );


        TokensCore::deposit(shared, obj, new_fa, utf8(b"Aptos"));
        Event::emit_qiaraburn_event(signer::address_of(sender), shared,amount,  timestamp::now_seconds());
    }

    /// Claims all accumulated protocol fees (SOL, USDC, etc.) owed to this burned Qiara holder
    /// and deposits them directly into their Shared storage.
    public entry fun claim_fees(sender: &signer,shared: String) acquires BurnedQiara, FeePool, Permissions {
        let sender_addr = signer::address_of(sender);
        Shared::assert_is_sub_owner(shared, bcs::to_bytes(&sender_addr));

        let burn_qiara = borrow_global_mut<BurnedQiara>(ADMIN);
        if (!table::contains(&burn_qiara.user_fees, shared)) {
            return
        };

        let pool = borrow_global<FeePool>(ADMIN);
        let user_fee = table::borrow_mut(&mut burn_qiara.user_fees, shared);
        accrue_user_fee_state(pool, user_fee);

        let perms = borrow_global<Permissions>(ADMIN);
        let shared_perm = Shared::give_permission(&perms.shared);

        let len = vector::length(&pool.tokens);
        let i = 0;
        while (i < len) {
            let token = *vector::borrow(&pool.tokens, i);
            if (table::contains(&user_fee.pending, token)) {
                let pending_ref = table::borrow_mut(&mut user_fee.pending, token);
                let claim_u64 = (*pending_ref as u64);

                if (claim_u64 > 0) {
                    let store = *table::borrow(&pool.stores, token);
                    let store_balance = fungible_asset::balance(store);
                    if (claim_u64 > store_balance) {
                        claim_u64 = store_balance;
                    };

                    if (claim_u64 > 0) {
                        *pending_ref = *pending_ref - (claim_u64 as u256);

                        let pool_storage_str = non_user_storage_helper(sender, &store);
                        let claimed_fa = TokensCore::withdraw(pool_storage_str, store, claim_u64, utf8(b"Aptos"));

                        let user_store = Shared::ensure_shared_fungible_storage(
                            shared,
                            TokensCore::get_metadata(token),
                            shared_perm
                        );
                        TokensCore::deposit(shared, user_store, claimed_fa, utf8(b"Aptos"));
                    };
                };
            };
            i = i + 1;
        };
    }

    /// Convenience entry: claims both QIARA inflation rewards and protocol fees in 1 tx
    public entry fun claim_all(sender: &signer,shared: String) acquires BurnedQiara, FeePool, Permissions {
        claim_rewards(sender, shared);
        claim_fees(sender, shared);
    }

    /// Claims accumulated QIARA inflation rewards based on burned amount and time elapsed
    public entry fun claim_rewards(sender: &signer, shared: String) acquires BurnedQiara, Permissions {
        let sender_addr = signer::address_of(sender);
        Shared::assert_is_sub_owner(shared, bcs::to_bytes(&sender_addr));

        let (_total_burned, _qiara_supply, _) = TokensQiara::get_ratio();

        let burn_qiara = borrow_global_mut<BurnedQiara>(ADMIN);
        let current_time = timestamp::now_seconds();

        let burned_amount = if (smart_table::contains(&burn_qiara.tracked_amounts, shared)) {
            *smart_table::borrow(&burn_qiara.tracked_amounts, shared)
        } else {
            0
        };

        if (burned_amount == 0) {
            return
        };

        let last_claim = if (smart_table::contains(&burn_qiara.user_claims, shared)) {
            smart_table::borrow(&burn_qiara.user_claims, shared).last_claim_timestamp
        } else {
            smart_table::add(&mut burn_qiara.user_claims, shared, UserClaimState { last_claim_timestamp: current_time });
            current_time
        };

        let time_elapsed = current_time - last_claim;
        let view_user_rank = Ranks::return_shared_rank(shared);
        let user_increased_reward_rate = Ranks::extract_gas_fee_reduction(view_user_rank);
        let (user_dedicated_reward_rate, _base_reward_rate) = calculate_increased_reward_rate((user_increased_reward_rate as u64));
        let reward = calculate_reward(burned_amount, user_dedicated_reward_rate, time_elapsed);

        if (smart_table::contains(&burn_qiara.user_claims, shared)) {
            let state = smart_table::borrow_mut(&mut burn_qiara.user_claims, shared);
            state.last_claim_timestamp = current_time;
        };

        if (reward > 0) {
            let perms = borrow_global<Permissions>(ADMIN);
            let qiara_perm = TokensQiara::give_permission(&perms.tokens_qiara);
            TokensQiara::mint_to_user(sender_addr, reward, &qiara_perm);
        };

        TokensQiara::emit_qiara_events();
    }

// === HELPER & VIEW FUNCTIONS === //


    #[view]
    public fun get_fee_pool_overview(): (u256, vector<FeePoolTokenView>) acquires FeePool {
        let pool = borrow_global<FeePool>(ADMIN);
        let result = vector::empty<FeePoolTokenView>();
        let len = vector::length(&pool.tokens);
        let i = 0;

        while (i < len) {
            let token = *vector::borrow(&pool.tokens, i);
            vector::push_back(&mut result, FeePoolTokenView {
                token,
                total_pool_collected: *table::borrow(&pool.total_collected, token),
                pool_index: *table::borrow(&pool.index, token),
            });
            i = i + 1;
        };

        (pool.total_weight, result)
    }

    #[view]
    public fun get_user_pending_fees(shared: String): (u256, vector<UserFeeView>) acquires BurnedQiara, FeePool {
        let pool = borrow_global<FeePool>(ADMIN);
        let burn_qiara = borrow_global<BurnedQiara>(ADMIN);

        let result = vector::empty<UserFeeView>();
        let has_user = table::contains(&burn_qiara.user_fees, shared);
        let len = vector::length(&pool.tokens);
        let i = 0;

        while (i < len) {
            let token = *vector::borrow(&pool.tokens, i);
            let global_idx = *table::borrow(&pool.index, token);
            let collected = *table::borrow(&pool.total_collected, token);

            let claimable: u256 = 0;
            if (has_user) {
                let user_fee = table::borrow(&burn_qiara.user_fees, shared);
                let existing_pending = if (table::contains(&user_fee.pending, token)) {
                    *table::borrow(&user_fee.pending, token)
                } else {
                    0
                };
                let user_idx = if (table::contains(&user_fee.checkpoint, token)) {
                    *table::borrow(&user_fee.checkpoint, token)
                } else {
                    0
                };
                let newly_earned = if (user_fee.weight > 0 && global_idx > user_idx) {
                    (user_fee.weight * (global_idx - user_idx)) / INDEX_SCALE
                } else {
                    0
                };
                claimable = existing_pending + newly_earned;
            };

            vector::push_back(&mut result, UserFeeView {
                token,
                claimable_amount: (claimable as u64),
                total_pool_collected: collected,
                pool_index: global_idx,
            });
            i = i + 1;
        };

        (pool.total_weight, result)
    }

    #[view]
    public fun calculate_reward(burned_amount: u64, reward_rate: u64, time_elapsed: u64): u64 {
        if (burned_amount == 0 || time_elapsed == 0 || reward_rate == 0) {
            return 0
        };
        let numerator = (burned_amount as u128) * (reward_rate as u128) * (time_elapsed as u128);
        let denominator = (PRECISION as u128) * (SECONDS_PER_YEAR as u128);
        (numerator / denominator) as u64
    }

    #[view]
    public fun get_user_burn_summary(shared_name: String): UserBurnSummary acquires BurnedQiara {
        let burn_qiara = borrow_global<BurnedQiara>(ADMIN);

        let default_amount = 0;
        let burned_amount = *smart_table::borrow_with_default(
            &burn_qiara.tracked_amounts,
            shared_name,
            &default_amount
        );

        let last_claim_timestamp = if (smart_table::contains(&burn_qiara.user_claims, shared_name)) {
            let claim = smart_table::borrow(&burn_qiara.user_claims, shared_name);
            claim.last_claim_timestamp
        } else {
            0
        };

        UserBurnSummary {
            burned_amount,
            last_claim_timestamp,
        }
    }

    #[view]
    public fun get_reward_rate(): u64 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraToken"), utf8(b"LOCKED_QIARA_REWARD_RATE")))
    }

    #[view]
    public fun get_required_conversion_rate(): u64 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraToken"), utf8(b"REQUIRED_BURNED_TOKENS_FOR_REWARDS")))
    }

    #[view]
    public fun calculate_increased_reward_rate(increase: u64): (u64, u64) {
        let reward_rate = TokensQiara::get_burned_qiara_rate();
        let scale = 100_000_000;
        let increased_rate = (((reward_rate as u128) * (increase as u128) / (scale as u128)) as u64);
        (increased_rate, reward_rate)
    }

    #[view]
    public fun calculate_required_locked_tokens_u256(shared_name: String, dolars: u256): (u256, u256, bool) {
        let conversion_rate = (get_required_conversion_rate() as u256);
        let user_burned = (get_user_burn_summary(shared_name).burned_amount as u256);

        if (user_burned == 0 || conversion_rate == 0) {
            return (0, user_burned, false)
        };

        let actual_user_dedicated_reward_rate = (dolars / 1_000_000_000_000_000_000) / conversion_rate;
        if (user_burned >= actual_user_dedicated_reward_rate) {
            return (actual_user_dedicated_reward_rate, user_burned, true)
        };
        (actual_user_dedicated_reward_rate, user_burned, false)
    }

    /// TEST ONLY: mints `amount` of `token` and routes it through add_fee,
    /// exactly like a real protocol fee. Admin-only.
    /// `amount` is in raw token units (6 decimals for most tokens, 9 for Solana).
    public entry fun admin_add_test_fees(admin: &signer, token: String, amount: u64) acquires FeePool, Permissions {
        assert!(signer::address_of(admin) == ADMIN, ERROR_NOT_ADMIN);
        assert!(amount > 0, ERROR_ZERO_AMOUNT);

        let perms = borrow_global<Permissions>(ADMIN);
        let core_perm = TokensCore::give_permission(&perms.token_core);
        let fa = TokensCore::mint(token, utf8(b"Aptos"), amount, core_perm);

        add_fee(admin, token, utf8(b"Aptos"), fa, Permission {});
    }

}