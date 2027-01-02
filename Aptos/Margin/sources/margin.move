module dev::QiaraMarginV103 {
    use std::signer;
    use std::string::{Self as String, String, utf8};
    use std::vector;
    use std::table::{Self, Table};
    use std::timestamp;
    use aptos_std::simple_map::{Self as map, SimpleMap as Map};

    use dev::QiaraRanksV103::{Self as Ranks};
    use dev::QiaraTokensMetadataV103::{Self as TokensMetadata};
    use dev::QiaraTokenTypesV103::{Self as TokensType};

    use dev::QiaraGenesisV4::{Self as Genesis};
    use dev::QiaraStorageV26::{Self as storage};
    use dev::QiaraSharedV18::{Self as Shared};

// === ERRORS === //
    const ERROR_NOT_ADMIN: u64 = 1;
    const ERROR_STAKE_LOCKED: u64 = 5;

// === ACCESS === //
    struct Access has store, key, drop {}
    struct Permission has key, drop {}

    public fun give_access(s: &signer): Access {
        assert!(signer::address_of(s) == @dev, ERROR_NOT_ADMIN);
        Access {}
    }

    public fun give_permission(_access: &Access): Permission {
        Permission {}
    }

// === STRUCTS === //
    struct TokenHoldings has key {
        // shared_storage_name -> token -> chain -> provider -> Credit
        holdings: Table<String, Table<String, Map<String, Map<String, Credit>>>>,
        credit: Table<String, Integer>,
        // Active locked USD margin for open perp positions (same scale as dep_usd in get_user_total_usd)
        perp_margin: Table<String, u256>,
        // Timestamp when user first accrued unpaid perp_debt (> 0 means user currently has perp_debt)
        perp_debt_since: Table<String, u64>,
    }

    struct TotalStaked has key {
        map: Map<String, Map<String, Map<String, u256>>>,
    }

    struct Integer has drop, key, store, copy {
        value: u256,
        isPositive: bool,
    }

    struct Credit has key, store, copy, drop {
        deposited: u256,
        borrowed: u256,
        virtual_borrow: u256,
        virtual_deposit: u256,
        staked: u256,
        stake_unlock: u64, // epoch at which it's unlocked
        stake_lock: u64,   // epoch at which it was locked
        stake_locked_fee: u256,
        rewards: u256,
        interest: u256,
        interest_index_snapshot: u256,
        incentive_deposit_index: u256,
        incentive_borrow_index: u256,
        perp_debt: u256,   // unpaid perp loss/interest in 1e18-scaled 9-dec token units
        last_update: u64,
    }

    struct Leverage has key, store, copy, drop {
        usd_weight: u256,
        total_lev_usd: u256,
    }

// === INIT === //
    fun init_module(admin: &signer) {
        if (!exists<Leverage>(@dev)) {
            move_to(admin, Leverage { total_lev_usd: 0, usd_weight: 0 });
        };
        if (!exists<TokenHoldings>(@dev)) {
            move_to(admin, TokenHoldings {
                holdings: table::new<String, Table<String, Map<String, Map<String, Credit>>>>(),
                credit: table::new<String, Integer>(),
                perp_margin: table::new<String, u256>(),
                perp_debt_since: table::new<String, u64>(),
            });
        };
        if (!exists<TotalStaked>(@dev)) {
            move_to(admin, TotalStaked { map: map::new<String, Map<String, Map<String, u256>>>() });
        };
    }

// === PERMISSIONED MUTATORS === //
    public fun update_global_l(amount: u64, leverage: u64, _cap: &Permission) acquires Leverage {
        let l = borrow_global_mut<Leverage>(@dev);
        assert!(amount > 0, 101);

        let amt = (amount as u256);
        let lev = (leverage as u256);

        l.usd_weight = l.usd_weight + amt;
        l.total_lev_usd = l.total_lev_usd + (amt * lev);
    }

    public fun add_perp_margin(shared: String, user: vector<u8>, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let holdings = borrow_global_mut<TokenHoldings>(@dev);
        let locked = find_perp_margin(holdings, shared);
        *locked = *locked + value;
    }

    public fun remove_perp_margin(shared: String, user: vector<u8>, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        p_remove_perp_margin(shared, value, _cap);
    }

    /// Keeper/liquidator-safe variant (authorized solely by Permission capability)
    public fun p_remove_perp_margin(shared: String, value: u256, _cap: Permission) acquires TokenHoldings {
        let holdings = borrow_global_mut<TokenHoldings>(@dev);
        let locked = find_perp_margin(holdings, shared);
        if (value > *locked) {
            *locked = 0;
        } else {
            *locked = *locked - value;
        };
    }

    public fun add_perp_debt(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        p_add_perp_debt(shared, token, chain, provider, value, _cap);
    }

    /// Keeper/liquidator-safe variant (e.g., called by liquidate_bankrupt_position)
    public fun p_add_perp_debt(shared: String, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        if (value == 0) { return };
        let holdings = borrow_global_mut<TokenHoldings>(@dev);
        {
            let balance = find_balance(holdings, shared, token, chain, provider);
            balance.perp_debt = balance.perp_debt + value;
        };
        let since_ref = find_perp_debt_since(holdings, shared);
        if (*since_ref == 0) {
            let now = timestamp::now_seconds();
            *since_ref = if (now == 0) { 1 } else { now };
        };
    }

    public fun remove_perp_debt(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        p_remove_perp_debt(shared, token, chain, provider, value, _cap);
    }

    /// Keeper/liquidator-safe variant (authorized solely by Permission capability)
    public fun p_remove_perp_debt(shared: String, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        if (value == 0) { return };
        let holdings = borrow_global_mut<TokenHoldings>(@dev);
        let became_zero = false;
        {
            let balance = find_balance(holdings, shared, token, chain, provider);
            if (value >= balance.perp_debt) {
                if (balance.perp_debt > 0) {
                    became_zero = true;
                };
                balance.perp_debt = 0;
            } else {
                balance.perp_debt = balance.perp_debt - value;
            };
        };

        if (became_zero && !scan_has_any_perp_debt(holdings, shared)) {
            let since_ref = find_perp_debt_since(holdings, shared);
            *since_ref = 0;
        };
    }

    // function for adding gas rewards for referalls 
    public fun add_credit_bypass_user(shared: String, value: u256, _cap: Permission) acquires TokenHoldings {
        let credit = find_credit(borrow_global_mut<TokenHoldings>(@dev), shared);

        if (credit.isPositive) {
            credit.value = credit.value + value;
        } else {
            if (value >= credit.value) {
                credit.value = value - credit.value;
                credit.isPositive = true;
            } else {
                credit.value = credit.value - value;
            };
        };
    }

    public fun add_credit(shared: String, user: vector<u8>, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let credit = find_credit(borrow_global_mut<TokenHoldings>(@dev), shared);

        if (credit.isPositive) {
            credit.value = credit.value + value;
        } else {
            if (value >= credit.value) {
                credit.value = value - credit.value;
                credit.isPositive = true;
            } else {
                credit.value = credit.value - value;
            };
        };
    }

    public fun remove_credit(shared: String, user: vector<u8>, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let holdings = borrow_global_mut<TokenHoldings>(@dev);
        let credit = find_credit(holdings, shared);

        if (credit.isPositive) {
            if (value > credit.value) {
                credit.value = value - credit.value;
                credit.isPositive = false;
            } else {
                credit.value = credit.value - value;
            };
        } else {
            credit.value = credit.value + value;
        };
    }

    public fun update_incentive_indices(shared: String, user: vector<u8>, token: String, chain: String, provider: String, deposit_index: u256, borrow_index: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.incentive_deposit_index = deposit_index;
        balance.incentive_borrow_index = borrow_index;
    }

    public fun update_interest_index(shared: String, user: vector<u8>, token: String, chain: String, provider: String, index: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.interest_index_snapshot = index;
    }

    public fun update_stake_locked_fee(shared: String, user: vector<u8>, token: String, chain: String, provider: String, index: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.stake_locked_fee = index;
    }

    public fun update_time(shared: String, user: vector<u8>, token: String, chain: String, provider: String, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.last_update = timestamp::now_seconds();
    }

    public fun add_deposit(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        p_add_deposit(shared, token, chain, provider, value, _cap);
    }

    /// Keeper/protocol-safe variant (authorized solely by Permission capability)
    public fun p_add_deposit(shared: String, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.deposited = balance.deposited + value;
    }

    public fun remove_deposit(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        p_remove_deposit(shared, token, chain, provider, value, _cap);
    }

    /// Keeper/liquidator-safe variant (authorized solely by Permission capability)
    public fun p_remove_deposit(shared: String, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        if (value > balance.deposited) {
            balance.deposited = 0;
        } else {
            balance.deposited = balance.deposited - value;
        };
    }

    public fun add_virtual_deposit(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.virtual_deposit = balance.virtual_deposit + value;
    }

    public fun remove_virtual_deposit(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        if (value > balance.virtual_deposit) {
            balance.virtual_deposit = 0;
        } else {
            balance.virtual_deposit = balance.virtual_deposit - value;
        };
    }

    public fun add_virtual_borrow(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        p_add_virtual_borrow(shared, token, chain, provider, value, _cap);
    }

    public fun p_add_virtual_borrow(shared: String, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.virtual_borrow = balance.virtual_borrow + value;
    }

    public fun remove_virtual_borrow(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        p_remove_virtual_borrow(shared, token, chain, provider, value, _cap);
    }

    public fun p_remove_virtual_borrow(shared: String, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        if (value > balance.virtual_borrow) {
            balance.virtual_borrow = 0;
        } else {
            balance.virtual_borrow = balance.virtual_borrow - value;
        };
    }

    public fun add_stake(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings, TotalStaked {
        Shared::assert_is_sub_owner(shared, user);
        {
            let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
            balance.staked = balance.staked + value;
        };
        let staked_value = find_staked_entry(borrow_global_mut<TotalStaked>(@dev), token, chain, provider);
        *staked_value = *staked_value + value;
    }

    public fun update_user_lock_period(shared: String, user: vector<u8>, token: String, chain: String, provider: String, current_epoch: u64, period: u64, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.stake_lock = current_epoch;
        balance.stake_unlock = current_epoch + period;
    }

    public fun remove_stake(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings, TotalStaked {
        Shared::assert_is_sub_owner(shared, user);

        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        let unlock_epoch = if (balance.stake_unlock > 0) { balance.stake_unlock } else { balance.stake_lock + 2 };
        assert!(unlock_epoch <= (Genesis::return_epoch() as u64), ERROR_STAKE_LOCKED);

        if (value > balance.staked) {
            balance.staked = 0;
        } else {
            balance.staked = balance.staked - value;
        };

        let staked_value = find_staked_entry(borrow_global_mut<TotalStaked>(@dev), token, chain, provider);
        if (value > *staked_value) {
            *staked_value = 0;
        } else {
            *staked_value = *staked_value - value;
        };
    }

    public fun add_borrow(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.borrowed = balance.borrowed + value;
    }

    public fun remove_borrow(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        if (value > balance.borrowed) {
            balance.borrowed = 0;
        } else {
            balance.borrowed = balance.borrowed - value;
        };
    }

    public fun add_interest(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.interest = balance.interest + value;
    }

    public fun remove_interest(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        if (value > balance.interest) {
            balance.interest = 0;
        } else {
            balance.interest = balance.interest - value;
        };
    }

    public fun add_rewards(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        balance.rewards = balance.rewards + value;
    }

    public fun remove_rewards(shared: String, user: vector<u8>, token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires TokenHoldings {
        Shared::assert_is_sub_owner(shared, user);
        let balance = find_balance(borrow_global_mut<TokenHoldings>(@dev), shared, token, chain, provider);
        if (value > balance.rewards) {
            balance.rewards = 0;
        } else {
            balance.rewards = balance.rewards - value;
        };
    }

// === PUBLIC VIEWS === //
    #[view]
    public fun return_user_position_keys(shared: String): (vector<String>, vector<String>, vector<String>) acquires TokenHoldings {
        let tokens_holdings = borrow_global<TokenHoldings>(@dev);
        let out_tokens = vector::empty<String>();
        let out_chains = vector::empty<String>();
        let out_providers = vector::empty<String>();

        if (!table::contains(&tokens_holdings.holdings, shared)) {
            return (out_tokens, out_chains, out_providers)
        };

        let user_holdings_ref = table::borrow(&tokens_holdings.holdings, shared);
        let tokens = TokensType::return_full_nick_names_list();
        let len_tokens = vector::length(&tokens);
        let i = 0;

        while (i < len_tokens) {
            let token = *vector::borrow(&tokens, i);
            if (table::contains(user_holdings_ref, token)) {
                let chain_map = table::borrow(user_holdings_ref, token);
                let chains = map::keys(chain_map);
                let len_chain = vector::length(&chains);
                let y = 0;
                while (y < len_chain) {
                    let chain = *vector::borrow(&chains, y);
                    let providers_map = map::borrow(chain_map, &chain);
                    let providers = map::keys(providers_map);
                    let len_providers = vector::length(&providers);
                    let x = 0;
                    while (x < len_providers) {
                        vector::push_back(&mut out_tokens, token);
                        vector::push_back(&mut out_chains, chain);
                        vector::push_back(&mut out_providers, *vector::borrow(&providers, x));
                        x = x + 1;
                    };
                    y = y + 1;
                };
            };
            i = i + 1;
        };

        (out_tokens, out_chains, out_providers)
    }

    #[view]
    public fun get_user_total_usd(shared: String): (u256, u256, u256, u256, u256, u256, u256, u256, u256, vector<Credit>) acquires TokenHoldings {
        let tokens_holdings = borrow_global<TokenHoldings>(@dev);
        let tokens = TokensType::return_full_nick_names_list();

        let total_staked = 0u256;
        let total_dep = 0u256;
        let total_margin = 0u256;
        let total_available = 0u256;
        let total_bor = 0u256;
        let total_rew = 0u256;
        let total_int = 0u256;
        let total_perp_debt_usd = 0u256;

        let len_tokens = vector::length(&tokens);
        let i = 0;
        let vect = vector::empty<Credit>();
        let (ltv_increase_missing, _, _) = Ranks::return_raw_shared_rank(shared);

        if (table::contains(&tokens_holdings.holdings, shared)) {
            let user_holdings_ref = table::borrow(&tokens_holdings.holdings, shared);

            while (i < len_tokens) {
                let token = *vector::borrow(&tokens, i);
                if (!table::contains(user_holdings_ref, token)) {
                    i = i + 1;
                    continue;
                };

                let metadata = TokensMetadata::get_coin_metadata_by_symbol(token);
                let price = (TokensMetadata::get_coin_metadata_price(&metadata) as u256);
                let denom = (TokensMetadata::get_coin_metadata_denom(&metadata) as u256);
                let base_efficiency = (TokensMetadata::get_coin_metadata_tier_efficiency(&metadata) as u256) * 10_000;
                let deflation_ltv_increase = (TokensMetadata::calculate_deflationary_bonus(TokensMetadata::get_coin_metadata_deflation_tier(&metadata)) as u256);
                let efficiency = calculate_increased_efficiency(base_efficiency + deflation_ltv_increase, ltv_increase_missing);

                let chain_map = table::borrow(user_holdings_ref, token);
                let chains = map::keys(chain_map);
                let len_chain = vector::length(&chains);
                let y = 0;

                while (y < len_chain) {
                    let chain = *vector::borrow(&chains, y);
                    let providers_map = map::borrow(chain_map, &chain);
                    let providers = map::keys(providers_map);
                    let len_providers = vector::length(&providers);
                    let x = 0;

                    while (x < len_providers) {
                        let provider = *vector::borrow(&providers, x);
                        let uv = *map::borrow(providers_map, &provider);
                        vector::push_back(&mut vect, uv);

                        if (denom > 0) {
                            let compounded_deposit = uv.deposited + uv.interest + uv.rewards;
                            let dep_usd = (compounded_deposit * price) / denom;
                            let bor_usd = (uv.borrowed * price) / denom;
                            let reward_usd = (uv.rewards * price) / denom;
                            let interest_usd = (uv.interest * price) / denom;
                            let perp_debt_usd = (uv.perp_debt * price) / denom;

                            let lock_epochs = if (uv.stake_unlock >= uv.stake_lock) {
                                ((uv.stake_unlock - uv.stake_lock) as u256)
                            } else {
                                0
                            };
                            let (_, _, staked_efficiency, _) = calculate_staked_increased_ltv(efficiency, lock_epochs);
                            let current_staked_usd = (((uv.staked * price) / denom) * staked_efficiency) / 100_000_000;

                            total_staked = total_staked + current_staked_usd;
                            total_dep = total_dep + dep_usd;
                            total_bor = total_bor + bor_usd;
                            total_rew = total_rew + reward_usd;
                            total_int = total_int + interest_usd;
                            total_perp_debt_usd = total_perp_debt_usd + perp_debt_usd;
                            total_margin = total_margin + ((dep_usd * efficiency) / 100_000_000);
                        };
                        x = x + 1;
                    };
                    y = y + 1;
                };
                i = i + 1;
            };
        };

        if (table::contains(&tokens_holdings.credit, shared)) {
            let credit = table::borrow(&tokens_holdings.credit, shared);
            if (credit.isPositive) {
                total_available = total_available + credit.value;
                total_margin = total_margin + credit.value;
            } else {
                total_available = if (total_available > credit.value) { total_available - credit.value } else { 0 };
                total_margin = if (total_margin > credit.value) { total_margin - credit.value } else { 0 };
            };
        };

        let locked_perp_margin = if (table::contains(&tokens_holdings.perp_margin, shared)) {
            *table::borrow(&tokens_holdings.perp_margin, shared)
        } else {
            0
        };

        let total_deductions = locked_perp_margin + total_perp_debt_usd;
        let deducted_margin = if (total_margin > total_deductions) {
            total_margin - total_deductions
        } else {
            0
        };

        let available_margin = if (deducted_margin > total_bor) {
            deducted_margin - total_bor
        } else {
            0
        };

        (
            total_dep,
            deducted_margin,
            available_margin,
            total_bor,
            total_available,
            total_rew,
            total_int,
            0, // avg_interest
            total_staked,
            vect
        )
    }

    #[view]
    public fun has_perp_debt(shared: String): bool acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        table::contains(&th.perp_debt_since, shared) && *table::borrow(&th.perp_debt_since, shared) > 0
    }

    #[view]
    public fun get_user_perp_debt_since(shared: String): u64 acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        if (table::contains(&th.perp_debt_since, shared)) {
            *table::borrow(&th.perp_debt_since, shared)
        } else {
            0
        }
    }

    #[view]
    public fun get_user_perp_margin(shared: String): u256 acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        if (table::contains(&th.perp_margin, shared)) {
            *table::borrow(&th.perp_margin, shared)
        } else {
            0
        }
    }

    #[view]
    public fun get_user_perp_debt(shared: String, token: String, chain: String, provider: String): u256 acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        read_balance(th, shared, token, chain, provider).perp_debt
    }

    #[view]
    public fun get_user_perp_debt_usd(shared: String): u256 acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        if (!table::contains(&th.holdings, shared)) {
            return 0
        };

        let user_holdings_ref = table::borrow(&th.holdings, shared);
        let tokens = TokensType::return_full_nick_names_list();
        let len_tokens = vector::length(&tokens);
        let i = 0;
        let total_debt_usd = 0u256;

        while (i < len_tokens) {
            let token = *vector::borrow(&tokens, i);
            if (table::contains(user_holdings_ref, token)) {
                let metadata = TokensMetadata::get_coin_metadata_by_symbol(token);
                let price = (TokensMetadata::get_coin_metadata_price(&metadata) as u256);
                let denom = (TokensMetadata::get_coin_metadata_denom(&metadata) as u256);

                if (denom > 0) {
                    let chain_map = table::borrow(user_holdings_ref, token);
                    let chains = map::keys(chain_map);
                    let len_chain = vector::length(&chains);
                    let y = 0;
                    while (y < len_chain) {
                        let chain = *vector::borrow(&chains, y);
                        let providers_map = map::borrow(chain_map, &chain);
                        let providers = map::keys(providers_map);
                        let len_providers = vector::length(&providers);
                        let x = 0;
                        while (x < len_providers) {
                            let uv = map::borrow(providers_map, vector::borrow(&providers, x));
                            if (uv.perp_debt > 0) {
                                total_debt_usd = total_debt_usd + ((uv.perp_debt * price) / denom);
                            };
                            x = x + 1;
                        };
                        y = y + 1;
                    };
                };
            };
            i = i + 1;
        };

        total_debt_usd
    }

    #[view]
    public fun get_user_perp_debt_details(shared: String): (vector<String>, vector<String>, vector<String>, vector<u256>, u64) acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        let out_tokens = vector::empty<String>();
        let out_chains = vector::empty<String>();
        let out_providers = vector::empty<String>();
        let out_amounts = vector::empty<u256>();
        let since = if (table::contains(&th.perp_debt_since, shared)) {
            *table::borrow(&th.perp_debt_since, shared)
        } else {
            0
        };

        if (!table::contains(&th.holdings, shared)) {
            return (out_tokens, out_chains, out_providers, out_amounts, since)
        };

        let user_holdings_ref = table::borrow(&th.holdings, shared);
        let tokens = TokensType::return_full_nick_names_list();
        let len_tokens = vector::length(&tokens);
        let i = 0;

        while (i < len_tokens) {
            let token = *vector::borrow(&tokens, i);
            if (table::contains(user_holdings_ref, token)) {
                let chain_map = table::borrow(user_holdings_ref, token);
                let chains = map::keys(chain_map);
                let len_chain = vector::length(&chains);
                let y = 0;
                while (y < len_chain) {
                    let chain = *vector::borrow(&chains, y);
                    let providers_map = map::borrow(chain_map, &chain);
                    let providers = map::keys(providers_map);
                    let len_providers = vector::length(&providers);
                    let x = 0;
                    while (x < len_providers) {
                        let provider = *vector::borrow(&providers, x);
                        let uv = map::borrow(providers_map, &provider);
                        if (uv.perp_debt > 0) {
                            vector::push_back(&mut out_tokens, token);
                            vector::push_back(&mut out_chains, chain);
                            vector::push_back(&mut out_providers, provider);
                            vector::push_back(&mut out_amounts, uv.perp_debt);
                        };
                        x = x + 1;
                    };
                    y = y + 1;
                };
            };
            i = i + 1;
        };

        (out_tokens, out_chains, out_providers, out_amounts, since)
    }

    #[view]
    public fun get_user_total_staked_qiara(shared: String): u256 acquires TokenHoldings {
        let tokens_holdings = borrow_global<TokenHoldings>(@dev);
        if (!table::contains(&tokens_holdings.holdings, shared)) {
            return 0
        };

        let token = utf8(b"Qiara");
        let user_holdings_ref = table::borrow(&tokens_holdings.holdings, shared);
        if (!table::contains(user_holdings_ref, token)) {
            return 0
        };

        let chain_map = table::borrow(user_holdings_ref, token);
        let chains = map::keys(chain_map);
        let len_chain = vector::length(&chains);
        let total_staked_qiara = 0u256;
        let y = 0;

        while (y < len_chain) {
            let chain = *vector::borrow(&chains, y);
            let providers_map = map::borrow(chain_map, &chain);
            let providers = map::keys(providers_map);
            let len_providers = vector::length(&providers);
            let x = 0;
            while (x < len_providers) {
                let provider = *vector::borrow(&providers, x);
                let uv = map::borrow(providers_map, &provider);
                total_staked_qiara = total_staked_qiara + uv.staked;
                x = x + 1;
            };
            y = y + 1;
        };

        total_staked_qiara
    }

    #[view]
    public fun get_total_staked_usd(): u256 acquires TotalStaked {
        if (!exists<TotalStaked>(@dev)) {
            return 0
        };

        let total_staked_ref = borrow_global<TotalStaked>(@dev);
        let tokens = map::keys(&total_staked_ref.map);
        let len_tokens = vector::length(&tokens);
        let i = 0;
        let total_staked_usd = 0u256;

        while (i < len_tokens) {
            let token = *vector::borrow(&tokens, i);
            if (token == utf8(b"Qiara")) {
                i = i + 1;
                continue;
            };

            let metadata = TokensMetadata::get_coin_metadata_by_symbol(token);
            let price = (TokensMetadata::get_coin_metadata_price(&metadata) as u256);
            let denom = (TokensMetadata::get_coin_metadata_denom(&metadata) as u256);

            if (denom > 0) {
                let chain_map = map::borrow(&total_staked_ref.map, &token);
                let chains = map::keys(chain_map);
                let len_chain = vector::length(&chains);
                let y = 0;

                while (y < len_chain) {
                    let chain = *vector::borrow(&chains, y);
                    let providers_map = map::borrow(chain_map, &chain);
                    let providers = map::keys(providers_map);
                    let len_providers = vector::length(&providers);
                    let x = 0;

                    while (x < len_providers) {
                        let provider = *vector::borrow(&providers, x);
                        let staked_amount = *map::borrow(providers_map, &provider);
                        total_staked_usd = total_staked_usd + ((staked_amount * price) / denom);
                        x = x + 1;
                    };
                    y = y + 1;
                };
            };
            i = i + 1;
        };

        total_staked_usd
    }

    #[view]
    public fun get_user_balance(shared: String, token: String, chain: String, provider: String): Credit acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        read_balance(th, shared, token, chain, provider)
    }

    #[view]
    public fun get_user_raw_balance(shared: String, token: String, chain: String, provider: String): (u256, u256, u256, u256, u256, u256, u256, u256, u256, u256, u256, u64, u64) acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        let balance = read_balance(th, shared, token, chain, provider);
        (
            balance.deposited,
            balance.borrowed,
            balance.virtual_deposit,
            balance.virtual_borrow,
            balance.staked,
            balance.rewards,
            balance.interest,
            balance.interest_index_snapshot,
            balance.incentive_deposit_index,
            balance.incentive_borrow_index,
            balance.stake_locked_fee,
            balance.last_update,
            balance.stake_lock
        )
    }

    #[view]
    public fun get_user_balances(shared: String, token: String): Map<String, Map<String, Credit>> acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        if (!table::contains(&th.holdings, shared)) {
            return map::new<String, Map<String, Credit>>()
        };
        let inner = table::borrow(&th.holdings, shared);
        if (!table::contains(inner, token)) {
            return map::new<String, Map<String, Credit>>()
        };
        *table::borrow(inner, token)
    }

    #[view]
    public fun get_user_all_balances(shared: String): Map<String, Map<String, Map<String, Credit>>> acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        if (!table::contains(&th.holdings, shared)) {
            return map::new<String, Map<String, Map<String, Credit>>>()
        };

        let inner = table::borrow(&th.holdings, shared);
        let tokens = TokensType::return_full_nick_names_list();
        let len_tokens = vector::length(&tokens);
        let out = map::new<String, Map<String, Map<String, Credit>>>();
        let i = 0;

        while (i < len_tokens) {
            let token = *vector::borrow(&tokens, i);
            if (table::contains(inner, token)) {
                map::add(&mut out, token, *table::borrow(inner, token));
            };
            i = i + 1;
        };

        out
    }

    #[view]
    public fun get_user_credit(shared: String): (u256, bool) acquires TokenHoldings {
        let th = borrow_global<TokenHoldings>(@dev);
        if (!table::contains(&th.credit, shared)) {
            return (0, true)
        };
        let credit = table::borrow(&th.credit, shared);
        (credit.value, credit.isPositive)
    }

    #[view]
    public fun calculate_staked_increased_ltv(base_ltv: u256, locked_for_epochs: u256): (u256, u256, u256, u256) {
        let max_ltv = storage::expect_u64(storage::viewConstant(utf8(b"QiaraMargin"), utf8(b"MAX_LTV_RATE"))) as u256;
        let staked_ltv_increase = storage::expect_u64(storage::viewConstant(utf8(b"QiaraMargin"), utf8(b"STAKED_LTV_INCREASE"))) as u256;
        let staked_ltv_increase_missing = storage::expect_u64(storage::viewConstant(utf8(b"QiaraMargin"), utf8(b"STAKED_LTV_INCREASE_MISSING"))) as u256;

        let ltv_increase_per_epoch = base_ltv + locked_for_epochs * staked_ltv_increase;
        let missing = if (100_000_000 > base_ltv) { 100_000_000 - base_ltv } else { 0 };
        let ltv_increase_per_epoch_missing = (missing * staked_ltv_increase_missing * locked_for_epochs) / 1_000_000 / 100;

        let final_increased_ltv = ltv_increase_per_epoch + ltv_increase_per_epoch_missing;
        if (final_increased_ltv > max_ltv) {
            final_increased_ltv = max_ltv;
        };
        (ltv_increase_per_epoch, ltv_increase_per_epoch_missing, final_increased_ltv, 0)
    }

    #[view]
    public fun calculate_increased_efficiency(base_efficiency: u256, efficiency_factor: u256): u256 {
        let max_allowed_ltv = (storage::expect_u64(storage::viewConstant(utf8(b"QiaraMargin"), utf8(b"MAX_LTV_RATE"))) as u256);
        let missing_increase = if (100_000_000 > base_efficiency) { 100_000_000 - base_efficiency } else { 0 };
        let efficiency_increase = (missing_increase * efficiency_factor) / 1_000_000 / 100;
        let new_efficiency = base_efficiency + efficiency_increase;

        if (new_efficiency > max_allowed_ltv) {
            max_allowed_ltv
        } else {
            new_efficiency
        }
    }

// === INTERNAL READ / MUT HELPERS === //
    fun empty_credit(): Credit {
        Credit {
            deposited: 0,
            borrowed: 0,
            virtual_borrow: 0,
            virtual_deposit: 0,
            staked: 0,
            stake_lock: 0,
            stake_unlock: 0,
            rewards: 0,
            interest: 0,
            interest_index_snapshot: 0,
            incentive_deposit_index: 0,
            incentive_borrow_index: 0,
            stake_locked_fee: 0,
            perp_debt: 0,
            last_update: 0,
        }
    }

    fun read_balance(th: &TokenHoldings, shared: String, token: String, chain: String, provider: String): Credit {
        if (!table::contains(&th.holdings, shared)) return empty_credit();
        let user_holdings = table::borrow(&th.holdings, shared);
        if (!table::contains(user_holdings, token)) return empty_credit();
        let chain_map = table::borrow(user_holdings, token);
        if (!map::contains_key(chain_map, &chain)) return empty_credit();
        let provider_map = map::borrow(chain_map, &chain);
        if (!map::contains_key(provider_map, &provider)) return empty_credit();
        *map::borrow(provider_map, &provider)
    }

    fun scan_has_any_perp_debt(th: &TokenHoldings, shared: String): bool {
        if (!table::contains(&th.holdings, shared)) {
            return false
        };
        let user_holdings_ref = table::borrow(&th.holdings, shared);
        let tokens = TokensType::return_full_nick_names_list();
        let len_tokens = vector::length(&tokens);
        let i = 0;

        while (i < len_tokens) {
            let token = *vector::borrow(&tokens, i);
            if (table::contains(user_holdings_ref, token)) {
                let chain_map = table::borrow(user_holdings_ref, token);
                let chains = map::keys(chain_map);
                let len_chain = vector::length(&chains);
                let y = 0;
                while (y < len_chain) {
                    let chain = *vector::borrow(&chains, y);
                    let providers_map = map::borrow(chain_map, &chain);
                    let providers = map::keys(providers_map);
                    let len_providers = vector::length(&providers);
                    let x = 0;
                    while (x < len_providers) {
                        let uv = map::borrow(providers_map, vector::borrow(&providers, x));
                        if (uv.perp_debt > 0) {
                            return true
                        };
                        x = x + 1;
                    };
                    y = y + 1;
                };
            };
            i = i + 1;
        };

        false
    }

    fun find_balance(feature_table: &mut TokenHoldings, shared: String, token: String, chain: String, provider: String): &mut Credit {
        if (!table::contains(&feature_table.holdings, shared)) {
            table::add(&mut feature_table.holdings, shared, table::new<String, Map<String, Map<String, Credit>>>());
        };
        let user_holdings = table::borrow_mut(&mut feature_table.holdings, shared);

        if (!table::contains(user_holdings, token)) {
            table::add(user_holdings, token, map::new<String, Map<String, Credit>>());
        };
        let holdings = table::borrow_mut(user_holdings, token);

        if (!map::contains_key(holdings, &chain)) {
            map::upsert(holdings, chain, map::new<String, Credit>());
        };
        let a = map::borrow_mut(holdings, &chain);

        if (!map::contains_key(a, &provider)) {
            let new_credit = empty_credit();
            new_credit.last_update = timestamp::now_seconds();
            map::upsert(a, provider, new_credit);
        };

        map::borrow_mut(a, &provider)
    }

    fun find_credit(feature_table: &mut TokenHoldings, shared: String): &mut Integer {
        if (!table::contains(&feature_table.credit, shared)) {
            table::add(&mut feature_table.credit, shared, Integer { value: 0, isPositive: true });
        };
        table::borrow_mut(&mut feature_table.credit, shared)
    }

    fun find_perp_margin(feature_table: &mut TokenHoldings, shared: String): &mut u256 {
        if (!table::contains(&feature_table.perp_margin, shared)) {
            table::add(&mut feature_table.perp_margin, shared, 0);
        };
        table::borrow_mut(&mut feature_table.perp_margin, shared)
    }

    fun find_perp_debt_since(feature_table: &mut TokenHoldings, shared: String): &mut u64 {
        if (!table::contains(&feature_table.perp_debt_since, shared)) {
            table::add(&mut feature_table.perp_debt_since, shared, 0);
        };
        table::borrow_mut(&mut feature_table.perp_debt_since, shared)
    }

    fun find_staked_entry(feature_table: &mut TotalStaked, token: String, chain: String, provider: String): &mut u256 {
        if (!map::contains_key(&feature_table.map, &token)) {
            map::add(&mut feature_table.map, copy token, map::create<String, Map<String, u256>>());
        };
        let user_holdings = map::borrow_mut(&mut feature_table.map, &token);

        if (!map::contains_key(user_holdings, &chain)) {
            map::add(user_holdings, copy chain, map::create<String, u256>());
        };
        let holdings = map::borrow_mut(user_holdings, &chain);

        if (!map::contains_key(holdings, &provider)) {
            map::add(holdings, copy provider, 0);
        };

        map::borrow_mut(holdings, &provider)
    }

// === HELPERS === //
    public fun get_utilization_ratio(shared: String): u256 acquires TokenHoldings {
        let (_, marginUSD, _, borrowUSD, _, _, _, _, _, _) = get_user_total_usd(shared);
        if (marginUSD == 0) {
            0
        } else {
            (borrowUSD * 100) / marginUSD
        }
    }
}