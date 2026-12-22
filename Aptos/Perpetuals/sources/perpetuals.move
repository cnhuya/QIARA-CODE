module dev::QiaraPerpsV93 {
    use std::signer;
    use std::string::{Self as String, String, utf8};
    use std::vector;
    use std::table;
    use std::timestamp;
    use std::bcs;
    use aptos_std::simple_map::{Self as map, SimpleMap as Map};
    use aptos_framework::account;

    use dev::QiaraMarginV101::{Self as Margin, Access as MarginAccess};
    use dev::QiaraRanksV101::{Self as Ranks, Access as RanksAccess};
    use event::QiaraEventV1::{Self as Event};
    use dev::QiaraTokensMetadataV101::{Self as TokensMetadata, Access as TokensMetadataAccess};

    use dev::QiaraSharedV18::{Self as Shared, Access as SharedAccess};
    use dev::QiaraVaultsV125::{Self as Market, Access as MarketAccess};
    use dev::QiaraLiquidityV125::{Self as Liquidity, Access as LiquidityAccess};

    use dev::QiaraOracleV18::{Self as Oracle, Access as OracleAccess};

    use dev::QiaraStorageV26::{Self as storage};
    use dev::QiaraCapabilitiesV26::{Self as capabilities};

    use dev::QiaraChainTypesV101::{Self as ChainTypes};
    use dev::QiaraTokenTypesV101::{Self as TokensTypes};

    use dev::QiaraGasV16::{Self as Gas, Access as GasAccess};
    use dev::QiaraPerpsOrdersV93::{Self as Orders};

// === ERRORS === //
    const ERROR_NOT_ADMIN: u64 = 1;
    const ERROR_LEVERAGE_TOO_LOW: u64 = 3;
    const ERROR_SENDER_DOESNT_MATCH_SIGNER: u64 = 4;
    const ERROR_ZERO_SIZE: u64 = 7;
    const ERROR_SIZE_TOO_SMALL: u64 = 8;
    const ERROR_USD_SIZE_TOO_SMALL: u64 = 9;
    const ERROR_NOT_AUTHORIZED_FOR_ORDER_EXECUTION: u64 = 10;
    const ERROR_PRICE_NOT_SETTLED: u64 = 11;
    const ERROR_INSUFFICIENT_MARGIN: u64 = 12;
    const ERROR_PENDING_PERP_DEBT: u64 = 13;
    const ERROR_POSITION_NOT_LIQUIDATABLE: u64 = 14;
    const ERROR_INSUFFICIENT_VAULT_LIQUIDITY: u64 = 15;

    const FUNDING_SCALE: u128 = 1_000_000_000_000;
    const MAX_FUNDING_APR: u256 = 100_000_000_000; // 10% APR at 100% skew (1e12 scale)
    const YEAR_SECONDS: u128 = 31_536_000;
    const SCALE_1E18: u256 = 1_000_000_000_000_000_000;
    const RATE_SCALE_1E8: u256 = 100_000_000;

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
    struct Permissions has key {
        margin: MarginAccess,
        market: MarketAccess,
        gas: GasAccess,
        shared: SharedAccess,
        ranks: RanksAccess,
        liquidity: LiquidityAccess,
    }

    struct Funding has store, key, drop, copy {
        rate: u128,
        previous_rate: u128,
        is_positive: bool,
    }

    struct Asset has store, key, drop {
        asset: String,
        shorts: u256,
        longs: u256,
        long_funding_index: u128,
        short_funding_index: u128,
        leverage: u32,
        funding: Funding,
        last_funding_update: u64,
    }

    struct ViewAsset has store, key, drop {
        asset: String,
        shorts: u256,
        longs: u256,
        oi: u256,
        long_funding_index: u128,
        short_funding_index: u128,
        leverage: u32,
        utilization: u64,
        price: u128,
        denom: u128,
        funding: Funding,
    }

    struct Position has copy, drop, store {
        owner: vector<u8>,              // Sub-owner bytes for keeper/zombie settlement
        size: u128,
        entry_price: u128,
        isLong: bool,
        leverage: u32,
        last_update: u64,               // Last interest accrual timestamp
        last_user_action: u64,          // Last user-initiated action (protects against flash-crash zombie liquidations)
        long_funding_index: u128,
        short_funding_index: u128,
        accrued_funding: u256,
        accrued_funding_is_profit: bool,
        accrued_interest: u256,         // 1e18-scaled 9-dec reserve_token units
        used_margin_usd: u256,          // Margin::get_user_total_usd scale (usd_val * 1e18)
        reserve_chain: String,
        reserve_provider: String,
        reserve_token: String,
        reserved_amount: u256,          // 1e18-scaled 9-dec, liquidity reserve (affects utilization)
        leverage_borrowed_amount: u256, // 1e18-scaled 9-dec, size * leverage (does NOT affect utilization)
        borrow_index_snapshot: u256, // to correctly calculate user borrow apr
    }

    struct ViewPosition has copy, drop, store, key {
        asset: String,
        used_margin: u256,
        usd_size: u256,
        size: u128,
        entry_price: u128,
        price: u256,
        isLong: bool,
        type_name: String,
        leverage: u32,
        pnl: u256,
        is_profit: bool,
        denom: u256,
        profit_fee: u256,
        last_update: u64,
        accrued_interest: u256,
        reserve_chain: String,
        reserve_provider: String,
        reserve_token: String,
        reserved_amount: u256,
        leverage_borrowed_amount: u256,
    }

    struct AssetBook has key, store {
        book: Map<String, Asset>,
    }

    struct UserBook has key, store {
        book: table::Table<String, Map<String, Position>>,
    }

    struct Markets has key, store {
        list: vector<String>,
    }

    const ADMIN: address = @dev;

    fun is_admin(caller: address): bool {
        let dao_address = account::create_resource_address(&@dev, b"QiaraDAO");
        caller == ADMIN || caller == dao_address
    }

// === INIT === //
    fun init_module(admin: &signer) {
        if (!exists<Markets>(@dev)) { move_to(admin, Markets { list: vector::empty<String>() }); };
        if (!exists<AssetBook>(@dev)) { move_to(admin, AssetBook { book: map::new<String, Asset>() }); };
        if (!exists<UserBook>(@dev)) { move_to(admin, UserBook { book: table::new<String, Map<String, Position>>() }); };
        if (!exists<Permissions>(@dev)) {
            move_to(admin, Permissions {
                ranks: Ranks::give_access(admin),
                gas: Gas::give_access(admin),
                margin: Margin::give_access(admin),
                market: Market::give_access(admin),
                shared: Shared::give_access(admin),
                liquidity: Liquidity::give_access(admin),
            });
        };

        let initial_markets = vector[
            utf8(b"Bitcoin"), utf8(b"Ethereum"), utf8(b"Sui"), utf8(b"Monad"),
            utf8(b"Virtuals"), utf8(b"Aptos"), utf8(b"Deepbook"), utf8(b"Solana")
        ];

        let i = 0;
        let len = vector::length(&initial_markets);
        while (i < len) {
            create_market(admin, *vector::borrow(&initial_markets, i));
            i = i + 1;
        };
    }

// === CAPABILITY FUNCTIONS === //
    public entry fun execute_order(signer: &signer, _shared: String, id: u64) acquires UserBook, AssetBook, Permissions {
        let (shared, user, asset, size, desired_price, isLong, leverage, reserve_chain, reserve_provider, reserve_token) = Orders::get_limit_order_deconstructed(id);
        Shared::assert_is_sub_owner(shared, bcs::to_bytes(&signer::address_of(signer)));
        assert!(capabilities::assert_wallet_capability(shared, utf8(b"QiaraPerps"), utf8(b"ORDER_EXECUTION")), ERROR_NOT_AUTHORIZED_FOR_ORDER_EXECUTION);

        Ranks::add_experience(shared, experience_for_action(), Ranks::give_permission(&borrow_global<Permissions>(@dev).ranks));
        let price = TokensMetadata::get_coin_metadata_price(&TokensMetadata::get_coin_metadata_by_symbol(copy asset));

        if (isLong) {
            assert!((price as u128) <= desired_price, ERROR_PRICE_NOT_SETTLED);
        } else {
            assert!((price as u128) >= desired_price, ERROR_PRICE_NOT_SETTLED);
        };

        execute_trade(signer, @0x0, user, shared, asset, (size as u256), (leverage as u64), isLong, reserve_chain, reserve_provider, reserve_token);
    }

// === ENTRY FUNCTIONS === //
    public entry fun create_market(_admin: &signer, name: String) acquires Markets, AssetBook {
        assert!(is_admin(signer::address_of(_admin)), ERROR_NOT_ADMIN);
        TokensTypes::ensure_valid_token_nick_name(name);

        let asset_book = borrow_global_mut<AssetBook>(@dev);
        if (!map::contains_key(&asset_book.book, &name)) {
            map::upsert(&mut asset_book.book, name, Asset {
                asset: name,
                shorts: 0,
                longs: 0,
                long_funding_index: 0,
                short_funding_index: 0,
                leverage: 0,
                funding: Funding { rate: 0, previous_rate: 0, is_positive: true },
                last_funding_update: timestamp::now_seconds(),
            });
        };

        let markets = borrow_global_mut<Markets>(@dev);
        if (!vector::contains(&markets.list, &name)) {
            vector::push_back(&mut markets.list, name);
        };
    }

    public entry fun trade(signer: &signer,user: vector<u8>,shared: String,asset: String,size: u256,leverage: u64,isLong: bool,reserve_chain: String,reserve_provider: String,reserve_token: String) acquires UserBook, AssetBook, Permissions {
        assert!(bcs::to_bytes(&signer::address_of(signer)) == user, ERROR_SENDER_DOESNT_MATCH_SIGNER);
        execute_trade(signer, @0x0, user, shared, asset, size, leverage, isLong, reserve_chain, reserve_provider, reserve_token);
    }

    public entry fun change_reserve(signer: &signer,user: vector<u8>,shared: String,asset: String,new_reserve_chain: String,new_reserve_provider: String,new_reserve_token: String) acquires UserBook, Permissions {
        assert!(bcs::to_bytes(&signer::address_of(signer)) == user, ERROR_SENDER_DOESNT_MATCH_SIGNER);
        change_reserve_internal(signer, user, shared, asset, new_reserve_chain, new_reserve_provider, new_reserve_token);
    }

    /// Permissionless fee collector: accrues ongoing borrow + leverage interest on an open
    /// position and eats from the user's LP shares in the reserve vault (without shrinking
    /// position.size or creating perp_debt mid-trade if cross-collateral).
    public entry fun collect_fees(_caller: &signer, shared: String, asset: String) acquires UserBook, Permissions {
        let user_book = borrow_global_mut<UserBook>(@dev);
        let position = find_position(copy shared, copy asset, user_book);
        assert!(position.size > 0, ERROR_ZERO_SIZE);

        let now = timestamp::now_seconds();
        accrue_position_interest(position, now);

        if (position.accrued_interest == 0) { return };

        let reserve_token = position.reserve_token;       // implicit copy for copyable types
        let reserve_chain = position.reserve_chain;
        let reserve_provider = position.reserve_provider;
        let interest = position.accrued_interest;

        let perms = borrow_global<Permissions>(@dev);

        let absorbed = Liquidity::absorb_perp_loss(
            shared,
            reserve_token,
            reserve_chain,
            reserve_provider,
            interest,
            Liquidity::give_permission(&perms.liquidity),
        );
        if (absorbed >= position.accrued_interest) {
            position.accrued_interest = 0;
        } else {
            position.accrued_interest = position.accrued_interest - absorbed;
        };
    }

    /// Closes an abandoned zombie position ONLY when BOTH:
    /// 1) `now >= last_user_action + ZOMBIE_GRACE_SECONDS` (protects fresh positions from flash crashes), AND
    /// 2) `unrealized_loss + accrued_interest >= ZOMBIE_BANKRUPTCY_THRESHOLD_BPS * user_total_collateral_usd`.
    public entry fun liquidate_bankrupt_position(keeper: &signer,target_shared: String,asset: String) acquires UserBook, AssetBook, Permissions {
        let now = timestamp::now_seconds();
        let asset_book = borrow_global_mut<AssetBook>(@dev);
        let asset_ref = map::borrow_mut(&mut asset_book.book, &asset);
        update_funding(asset_ref, now);

        let user_book = borrow_global_mut<UserBook>(@dev);
        let position = find_position(copy target_shared, copy asset, user_book);
        assert!(position.size > 0, ERROR_ZERO_SIZE);

        // Capture fields into locals up front (copy only works on locals, not field paths,
        // and this guarantees the original values survive clear_position_fields below).
        let r_token = position.reserve_token;
        let r_chain = position.reserve_chain;
        let r_provider = position.reserve_provider;
        let old_owner = position.owner;

        let zombie_grace = zombie_grace_seconds();
        assert!(now >= position.last_user_action + zombie_grace, ERROR_POSITION_NOT_LIQUIDATABLE);

        accrue_position_interest(position, now);

        let meta = TokensMetadata::get_coin_metadata_by_symbol(copy asset);
        let price = (TokensMetadata::get_coin_metadata_price(&meta) as u256);
        let asset_denom = (TokensMetadata::get_coin_metadata_denom(&meta) as u256);

        let rmeta = TokensMetadata::get_coin_metadata_by_symbol(copy r_token);
        let rprice = (TokensMetadata::get_coin_metadata_price(&rmeta) as u256);
        let rdenom = (TokensMetadata::get_coin_metadata_denom(&rmeta) as u256);
        assert!(asset_denom > 0 && rprice > 0 && rdenom > 0, ERROR_POSITION_NOT_LIQUIDATABLE);

        let curr_size = (position.size as u256);
        let curr_price = (position.entry_price as u256);

        let (price_pnl, price_pos) = calculate_pnl(position.isLong, curr_price, price, curr_size);
        let (f_amt, f_pos) = calculate_funding_pnl(
            position.isLong,
            curr_size * curr_price,
            position.long_funding_index,
            position.short_funding_index,
            asset_ref.long_funding_index,
            asset_ref.short_funding_index
        );
        let (p1, p1_pos) = combine_signed(price_pnl, price_pos, f_amt, f_pos);
        let (gross_raw, gross_pos) = combine_signed(p1, p1_pos, position.accrued_funding, position.accrued_funding_is_profit);

        let gross_res_scaled = ((gross_raw * rdenom) / (asset_denom * rprice)) * SCALE_1E18;
        let (net_res_scaled, net_is_profit) = combine_signed(gross_res_scaled, gross_pos, position.accrued_interest, false);

        assert!(!net_is_profit && net_res_scaled > 0, ERROR_POSITION_NOT_LIQUIDATABLE);

        // Compare net loss in Margin's USD scale against user's gross deposited USD
        let loss_usd_margin_scale = (net_res_scaled * rprice) / rdenom;
        let (total_dep_usd, _, _, _, _, _, _, _, _, _) = Margin::get_user_total_usd(copy target_shared);
        let threshold_bps = zombie_bankruptcy_threshold_bps();
        assert!(
            total_dep_usd == 0 || (loss_usd_margin_scale * RATE_SCALE_1E8) >= (total_dep_usd * threshold_bps),
            ERROR_POSITION_NOT_LIQUIDATABLE
        );

        let perms = borrow_global<Permissions>(@dev);
        
        
        

        let old_perp_type: u8 = if (position.isLong) { 1 } else { 2 };
        update_asset_leverage(asset_ref, curr_size, (position.leverage as u64), old_perp_type, false);

        if (position.reserved_amount > 0) {
            let requested_u64 = ((position.reserved_amount / SCALE_1E18) as u64);
            if (requested_u64 > 0) {
                Market::p_virtual_repay(
                    keeper, copy target_shared, copy old_owner,
                    copy r_token, copy r_chain, copy r_provider,
                    requested_u64, Market::give_permission(&perms.market),
                );
            };
        };

        if (position.leverage_borrowed_amount > 0) {
            Liquidity::remove_perp_leverage_borrow(
                copy r_token, copy r_chain, copy r_provider,
                position.leverage_borrowed_amount, Liquidity::give_permission(&perms.liquidity),
            );
        };

        if (position.used_margin_usd > 0) {
            Margin::p_remove_perp_margin(copy target_shared, position.used_margin_usd, Margin::give_permission(&perms.margin));
        };

        let old_lev = (position.leverage as u64);
        let old_is_long = position.isLong;

        // Clear position
        clear_position_fields(position);

        // Settle loss: auto-absorb from reserve vault first, remainder to perp_debt
        let absorbed = Liquidity::absorb_perp_loss(
            copy target_shared, copy r_token, copy r_chain, copy r_provider, net_res_scaled, Liquidity::give_permission(&perms.liquidity),
        );
        if (net_res_scaled > absorbed) {
            let shortfall = net_res_scaled - absorbed;
            Margin::p_add_perp_debt(
                copy target_shared, copy r_token, copy r_chain, copy r_provider, shortfall, Margin::give_permission(&perms.margin),
            );
        };

        let min_ratio = (Gas::get_minimum_perp_reserve_ratio() as u256);
        Gas::change_reserve_ratio(copy asset, min_ratio, curr_size, Gas::give_permission(&perms.gas));

        emit_position_event(
            signer::address_of(keeper), old_owner, target_shared, old_perp_type,
            curr_size, old_lev, asset, price, utf8(b"Zombie Liquidated"),
            r_chain, r_provider, r_token, old_is_long, 0
        );
    }


// === PERMISSIONLESS INTERFACE === //
    public fun p_trade(validator: &signer,user: vector<u8>,shared: String,asset: String,size: u256,leverage: u64,isLong: bool,reserve_chain: String,reserve_provider: String,reserve_token: String,_perm: Permission) acquires UserBook, AssetBook, Permissions {
        execute_trade(validator, signer::address_of(validator), user, shared, asset, size, leverage, isLong, reserve_chain, reserve_provider, reserve_token);
    }

    public fun p_change_reserve(validator: &signer,user: vector<u8>,shared: String,asset: String,new_reserve_chain: String,new_reserve_provider: String,new_reserve_token: String,_perm: Permission) acquires UserBook, Permissions {
        change_reserve_internal(validator, user, shared, asset, new_reserve_chain, new_reserve_provider, new_reserve_token);
    }

// === CORE TRADE & POSITION HELPERS === //
    fun change_reserve_internal(signer: &signer,user: vector<u8>,shared: String,asset: String,new_reserve_chain: String,new_reserve_provider: String,new_reserve_token: String) acquires UserBook, Permissions {
        ChainTypes::ensure_valid_chain_name(new_reserve_chain);
        TokensTypes::ensure_valid_token_nick_name(new_reserve_token);
        Shared::assert_is_sub_owner(copy shared, copy user);
        assert!(!Margin::has_perp_debt(copy shared), ERROR_PENDING_PERP_DEBT);

        let user_book = borrow_global_mut<UserBook>(@dev);
        let position = find_position(copy shared, copy asset, user_book);
        assert!(position.size > 0, ERROR_ZERO_SIZE);

        let now = timestamp::now_seconds();
        accrue_position_interest(position, now);
        position.last_user_action = now;

        let perms = borrow_global<Permissions>(@dev);
        migrate_position_reserve(
            signer, perms, position, copy shared, copy user, copy asset,
            copy new_reserve_chain, copy new_reserve_provider, copy new_reserve_token
        );

        let data = vector[
            Event::create_data_struct(utf8(b"user"), utf8(b"vector<u8>"), user),
            Event::create_data_struct(utf8(b"shared"), utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(utf8(b"asset"), utf8(b"string"), bcs::to_bytes(&asset)),
            Event::create_data_struct(utf8(b"new_reserve_chain"), utf8(b"string"), bcs::to_bytes(&new_reserve_chain)),
            Event::create_data_struct(utf8(b"new_reserve_provider"), utf8(b"string"), bcs::to_bytes(&new_reserve_provider)),
            Event::create_data_struct(utf8(b"new_reserve_token"), utf8(b"string"), bcs::to_bytes(&new_reserve_token)),
        ];
        Event::emit_perps_event(utf8(b"Reserve Changed"), data);
    }

    fun update_funding(asset: &mut Asset, now: u64) {
        let dt = if (now > asset.last_funding_update) { now - asset.last_funding_update } else { 0 };
        if (dt == 0) return;
        asset.last_funding_update = now;

        let total_oi = asset.longs + asset.shorts;
        if (total_oi == 0) {
            asset.funding.previous_rate = asset.funding.rate;
            asset.funding.rate = 0;
            return
        };

        let is_positive = asset.longs >= asset.shorts;
        let imbalance = if (is_positive) {
            asset.longs - asset.shorts
        } else {
            asset.shorts - asset.longs
        };

        let rate_u256 = (imbalance * MAX_FUNDING_APR) / total_oi;
        let rate = (rate_u256 as u128);

        asset.funding.previous_rate = asset.funding.rate;
        asset.funding.rate = rate;
        asset.funding.is_positive = is_positive;

        let delta = (rate * (dt as u128)) / YEAR_SECONDS;
        if (is_positive) {
            asset.long_funding_index = asset.long_funding_index + delta;
        } else {
            asset.short_funding_index = asset.short_funding_index + delta;
        };
    }

    fun execute_trade(signer: &signer,validator: address,user: vector<u8>,shared: String,asset: String,size: u256,leverage: u64,isLong: bool,reserve_chain: String,reserve_provider: String,reserve_token: String,) acquires UserBook, AssetBook, Permissions {
        ensure_safety(copy asset, size, copy reserve_chain, copy reserve_provider, copy reserve_token);
        Shared::assert_is_sub_owner(copy shared, copy user);
        let _ = Oracle::get_fresh_price(asset);
        assert!(leverage >= 100, ERROR_LEVERAGE_TOO_LOW);
        assert!(size > 0, ERROR_ZERO_SIZE);

        let perms = borrow_global<Permissions>(@dev);

        let asset_book = borrow_global_mut<AssetBook>(@dev);
        let asset_ref = map::borrow_mut(&mut asset_book.book, &asset);
        let total_oi = asset_ref.shorts + asset_ref.longs;
        update_funding(asset_ref, timestamp::now_seconds());

        let meta = TokensMetadata::get_coin_metadata_by_symbol(copy asset);
        let price = (TokensMetadata::get_coin_metadata_price(&meta) as u256);
        let asset_denom = (TokensMetadata::get_coin_metadata_denom(&meta) as u256);
        assert!(price > 0 && asset_denom > 0, ERROR_USD_SIZE_TOO_SMALL);

        let user_book = borrow_global_mut<UserBook>(@dev);
        let position = find_position(copy shared, copy asset, user_book);

        // Allow closing/reducing even with perp_debt, but block opening/adding/flipping while in debt
        let is_closing_only = position.size > 0 && position.isLong != isLong && size <= (position.size as u256);
        if (!is_closing_only) {
            assert!(!Margin::has_perp_debt(copy shared), ERROR_PENDING_PERP_DEBT);
        };

        // Track average leverage in Gas ONLY when increasing exposure
        if (position.size == 0 || position.isLong == isLong) {
            let usd_amount = TokensMetadata::getValue(copy asset, size);
            Gas::add_leverage(copy asset, leverage, usd_amount, Gas::give_permission(&perms.gas));
        } else if (size > (position.size as u256)) {
            let flip_size = size - (position.size as u256);
            let usd_amount = TokensMetadata::getValue(copy asset, flip_size);
            Gas::add_leverage(copy asset, leverage, usd_amount, Gas::give_permission(&perms.gas));
        };

        let (
            closed_size,
            close_entry_price,
            gross_pnl_raw,
            gross_is_profit
        ) = calculate_position(
            signer, validator, perms, copy asset, copy user, copy shared,
            asset_ref, position, size, leverage, isLong, price, asset_denom,
            reserve_chain, reserve_provider, reserve_token,
        );

        if (closed_size > 0) {
            let min_ratio = (Gas::get_minimum_perp_reserve_ratio() as u256);
            let ratio = if (gross_is_profit && gross_pnl_raw > 0) {
                let r = (gross_pnl_raw * 1_000_000) / (closed_size * close_entry_price);
                if (r < min_ratio) { min_ratio } else { r }
            } else {
                min_ratio
            };
            Gas::change_reserve_ratio(copy asset, ratio, closed_size, Gas::give_permission(&perms.gas));
        };
    }

    fun calculate_position(signer: &signer,validator: address,perms: &Permissions,assetName: String,user: vector<u8>,shared: String,asset: &mut Asset,position: &mut Position,added_size: u256,leverage: u64,isLong: bool,price: u256,asset_denom: u256,reserve_chain: String,reserve_provider: String,reserve_token: String,): (u256, u256, u256, bool) {
        let now = timestamp::now_seconds();
        let perp_type: u8 = if (isLong) { 1 } else { 2 };

        // ---- Case 1: Open New ----
        if (position.size == 0) {
            let added_margin_usd = compute_used_margin_usd(added_size, price, asset_denom, (leverage as u256));
            let (_, _, available_margin, _, _, _, _, _, _, _) = Margin::get_user_total_usd(copy shared);
            assert!(available_margin >= added_margin_usd, ERROR_INSUFFICIENT_MARGIN);

            Margin::add_perp_margin(copy shared, copy user, added_margin_usd, Margin::give_permission(&perms.margin));

            position.owner = copy user;
            position.size = (added_size as u128);
            position.leverage = (leverage as u32);
            position.isLong = isLong;
            position.entry_price = (price as u128);
            position.last_update = now;
            position.last_user_action = now;
            position.long_funding_index = asset.long_funding_index;
            position.short_funding_index = asset.short_funding_index;
            position.accrued_funding = 0;
            position.accrued_funding_is_profit = true;
            position.accrued_interest = 0;
            position.used_margin_usd = added_margin_usd;
            position.reserve_chain = copy reserve_chain;
            position.reserve_provider = copy reserve_provider;
            position.reserve_token = copy reserve_token;
            position.borrow_index_snapshot = Liquidity::accrue_perp_borrow_index(copy reserve_token, copy reserve_chain, copy reserve_provider);

            let (reserved_target, lev_target) = compute_reserve_and_leverage_targets(
                added_size, price, asset_denom, (leverage as u256), copy reserve_token
            );
            assert_vault_liquidity(copy reserve_token, copy reserve_chain, copy reserve_provider, reserved_target);
            
            position.reserved_amount = if (reserved_target > 0) {
                let req_u64 = ((reserved_target / SCALE_1E18) as u64);
                if (req_u64 > 0) {
                    Market::p_virtual_borrow(
                        signer, copy shared, copy user,
                        copy reserve_token, copy reserve_chain, copy reserve_provider,
                        req_u64, Market::give_permission(&perms.market),
                    )
                } else { 0 }
            } else { 0 };
            assert!(position.reserved_amount > 0 || reserved_target == 0, ERROR_INSUFFICIENT_VAULT_LIQUIDITY);
            position.leverage_borrowed_amount = lev_target;
            if (lev_target > 0) {
                Liquidity::add_perp_leverage_borrow(
                    copy reserve_token, copy reserve_chain, copy reserve_provider,
                    lev_target, Liquidity::give_permission(&perms.liquidity),
                );
            };

            update_asset_leverage(asset, added_size, leverage, perp_type, true);
            emit_position_event(
                validator, user, shared, perp_type, added_size, leverage, assetName, price,
                utf8(b"Open Position"), reserve_chain, reserve_provider, reserve_token, isLong, 0
            );
            return (0, 0, 0, true)
        };

        let curr_size = (position.size as u256);
        let curr_lev = (position.leverage as u256);
        let curr_price = (position.entry_price as u256);

        // Accrue ongoing interest on existing borrows up to now
        accrue_position_interest(position, now);

        // ---- Case 2: Increase Size (Same Side) ----
        if (position.isLong == isLong) {
            let added_margin_usd = compute_used_margin_usd(added_size, price, asset_denom, (leverage as u256));
            let (_, _, available_margin, _, _, _, _, _, _, _) = Margin::get_user_total_usd(copy shared);
            assert!(available_margin >= added_margin_usd, ERROR_INSUFFICIENT_MARGIN);

            Margin::add_perp_margin(copy shared, copy user, added_margin_usd, Margin::give_permission(&perms.margin));

            let (f_amt, f_pos) = calculate_funding_pnl(
                position.isLong, curr_size * curr_price,
                position.long_funding_index, position.short_funding_index,
                asset.long_funding_index, asset.short_funding_index
            );
            let (new_acc_f, new_acc_f_pos) = combine_signed(position.accrued_funding, position.accrued_funding_is_profit, f_amt, f_pos);

            let new_size = curr_size + added_size;
            position.owner = copy user;
            position.size = (new_size as u128);
            position.leverage = (((curr_size * curr_lev + added_size * (leverage as u256)) / new_size) as u32);
            position.entry_price = (((curr_size * curr_price + added_size * price) / new_size) as u128);
            position.last_update = now;
            position.last_user_action = now;
            position.long_funding_index = asset.long_funding_index;
            position.short_funding_index = asset.short_funding_index;
            position.accrued_funding = new_acc_f;
            position.accrued_funding_is_profit = new_acc_f_pos;
            position.used_margin_usd = position.used_margin_usd + added_margin_usd;

            let same_reserve = position.reserve_chain == reserve_chain
                && position.reserve_provider == reserve_provider
                && position.reserve_token == reserve_token;

            if (!same_reserve) {
                migrate_position_reserve(
                    signer, perms, position, copy shared, copy user, copy assetName,
                    copy reserve_chain, copy reserve_provider, copy reserve_token
                );
            } else {
                let (new_reserved_target, new_lev_target) = compute_reserve_and_leverage_targets(
                    new_size, price, asset_denom, (position.leverage as u256), copy reserve_token
                );
                adjust_same_vault_borrows(
                    signer, perms, position, copy shared, copy user, new_reserved_target, new_lev_target
                );
            };

            update_asset_leverage(asset, added_size, leverage, perp_type, true);
            emit_position_event(
                validator, user, shared, perp_type, added_size, leverage, assetName, price,
                utf8(b"Add Size"), reserve_chain, reserve_provider, reserve_token, isLong, 0
            );
            return (0, 0, 0, true)
        };

        let old_perp_type: u8 = if (position.isLong) { 1 } else { 2 };
        let old_leverage = (position.leverage as u64);
        let old_r_chain = position.reserve_chain;
        let old_r_provider = position.reserve_provider;
        let old_r_token = position.reserve_token;
        // ---- Case 3: Flip / Fully Close ----
        if (added_size >= curr_size) {
            let (pnl, is_profit) = calculate_pnl(position.isLong, curr_price, price, curr_size);
            let (f_amt, f_pos) = calculate_funding_pnl(
                position.isLong, curr_size * curr_price,
                position.long_funding_index, position.short_funding_index,
                asset.long_funding_index, asset.short_funding_index
            );
            let (p1, p1_pos) = combine_signed(pnl, is_profit, f_amt, f_pos);
            let (gross_raw, gross_pos) = combine_signed(p1, p1_pos, position.accrued_funding, position.accrued_funding_is_profit);

            let old_interest = position.accrued_interest;
            let old_used_margin = position.used_margin_usd;
            let old_reserved = position.reserved_amount;
            let old_lev_borrowed = position.leverage_borrowed_amount;

            update_asset_leverage(asset, curr_size, old_leverage, old_perp_type, false);

            if (old_reserved > 0) {
                let req_u64 = ((old_reserved / SCALE_1E18) as u64);
                if (req_u64 > 0) {
                    Market::p_virtual_repay(
                        signer, copy shared, copy user,
                        copy old_r_token, copy old_r_chain, copy old_r_provider,
                        req_u64, Market::give_permission(&perms.market),
                    );
                };
            };
            if (old_lev_borrowed > 0) {
                Liquidity::remove_perp_leverage_borrow(
                    copy old_r_token, copy old_r_chain, copy old_r_provider,
                    old_lev_borrowed, Liquidity::give_permission(&perms.liquidity),
                );
            };
            if (old_used_margin > 0) {
                Margin::remove_perp_margin(copy shared, copy user, old_used_margin, Margin::give_permission(&perms.margin));
            };

            let fee_res_scaled = settle_close_pnl(
                perms, copy shared, copy user, copy assetName,
                gross_raw, gross_pos, old_interest, (old_leverage as u256),
                asset_denom, copy old_r_chain, copy old_r_provider, copy old_r_token
            );

            let remaining_size = added_size - curr_size;
            if (remaining_size > 0) {
                // Block opening the flipped leg if closing the old leg created unpaid perp_debt
                assert!(!Margin::has_perp_debt(copy shared), ERROR_PENDING_PERP_DEBT);

                let flip_margin_usd = compute_used_margin_usd(remaining_size, price, asset_denom, (leverage as u256));
                let (_, _, available_margin, _, _, _, _, _, _, _) = Margin::get_user_total_usd(copy shared);
                assert!(available_margin >= flip_margin_usd, ERROR_INSUFFICIENT_MARGIN);

                Margin::add_perp_margin(copy shared, copy user, flip_margin_usd, Margin::give_permission(&perms.margin));

                position.owner = copy user;
                position.size = (remaining_size as u128);
                position.leverage = (leverage as u32);
                position.isLong = isLong;
                position.entry_price = (price as u128);
                position.last_update = now;
                position.last_user_action = now;
                position.long_funding_index = asset.long_funding_index;
                position.short_funding_index = asset.short_funding_index;
                position.accrued_funding = 0;
                position.accrued_funding_is_profit = true;
                position.accrued_interest = 0;
                position.used_margin_usd = flip_margin_usd;
                position.reserve_chain = copy reserve_chain;
                position.reserve_provider = copy reserve_provider;
                position.reserve_token = copy reserve_token;
                position.borrow_index_snapshot = Liquidity::accrue_perp_borrow_index(copy reserve_token, copy reserve_chain, copy reserve_provider);

                let (flip_res_target, flip_lev_target) = compute_reserve_and_leverage_targets(
                    remaining_size, price, asset_denom, (leverage as u256), copy reserve_token
                );
                assert_vault_liquidity(copy reserve_token, copy reserve_chain, copy reserve_provider, flip_res_target);
                position.reserved_amount = if (flip_res_target > 0) {
                    let req_u64 = ((flip_res_target / SCALE_1E18) as u64);
                    if (req_u64 > 0) {
                        Market::p_virtual_borrow(
                            signer, copy shared, copy user,
                            copy reserve_token, copy reserve_chain, copy reserve_provider,
                            req_u64, Market::give_permission(&perms.market),
                        )
                    } else { 0 }
                } else { 0 };

                position.leverage_borrowed_amount = flip_lev_target;
                if (flip_lev_target > 0) {
                    Liquidity::add_perp_leverage_borrow(
                        copy reserve_token, copy reserve_chain, copy reserve_provider,
                        flip_lev_target, Liquidity::give_permission(&perms.liquidity),
                    );
                };

                update_asset_leverage(asset, remaining_size, leverage, perp_type, true);
                emit_position_event(
                    validator, user, shared, perp_type, added_size, leverage, assetName, price,
                    utf8(b"Reduce & Flip Side"), reserve_chain, reserve_provider, reserve_token, isLong, fee_res_scaled
                );
            } else {
                clear_position_fields(position);
                emit_position_event(
                    validator, user, shared, perp_type, added_size, old_leverage, assetName, price,
                    utf8(b"Close"), old_r_chain, old_r_provider, old_r_token, isLong, fee_res_scaled
                );
            };

            return (curr_size, curr_price, gross_raw, gross_pos)
        };

        // ---- Case 4: Partial Close ----
        let (pnl, is_profit) = calculate_pnl(position.isLong, curr_price, price, added_size);
        let (f_amt, f_pos) = calculate_funding_pnl(
            position.isLong, added_size * curr_price,
            position.long_funding_index, position.short_funding_index,
            asset.long_funding_index, asset.short_funding_index
        );

        let acc_f_portion = (position.accrued_funding * added_size) / curr_size;
        position.accrued_funding = position.accrued_funding - acc_f_portion;

        let acc_int_portion = (position.accrued_interest * added_size) / curr_size;
        position.accrued_interest = position.accrued_interest - acc_int_portion;

        let unlock_margin_usd = (position.used_margin_usd * added_size) / curr_size;
        position.used_margin_usd = position.used_margin_usd - unlock_margin_usd;
        if (unlock_margin_usd > 0) {
            Margin::remove_perp_margin(copy shared, copy user, unlock_margin_usd, Margin::give_permission(&perms.margin));
        };

        let (p1, p1_pos) = combine_signed(pnl, is_profit, f_amt, f_pos);
        let (gross_raw, gross_pos) = combine_signed(p1, p1_pos, acc_f_portion, position.accrued_funding_is_profit);

        let fee_res_scaled = settle_close_pnl(
            perms, copy shared, copy user, copy assetName,
            gross_raw, gross_pos, acc_int_portion, (old_leverage as u256),
            asset_denom, copy old_r_chain, copy old_r_provider, copy old_r_token
        );

        position.size = ((curr_size - added_size) as u128);
        position.last_update = now;
        position.last_user_action = now;

        let (new_res_target, new_lev_target) = compute_reserve_and_leverage_targets(
            (position.size as u256), curr_price, asset_denom, (position.leverage as u256), copy old_r_token
        );
        adjust_same_vault_borrows(
            signer, perms, position, copy shared, copy user, new_res_target, new_lev_target
        );

        update_asset_leverage(asset, added_size, old_leverage, old_perp_type, false);
        emit_position_event(
            validator, user, shared, perp_type, added_size, old_leverage, assetName, price,
            utf8(b"Partial Close"), old_r_chain, old_r_provider, old_r_token, isLong, fee_res_scaled
        );

        (added_size, curr_price, gross_raw, gross_pos)
    }

    fun settle_close_pnl(perms: &Permissions,shared: String,user: vector<u8>,_asset_name: String,gross_raw: u256,gross_pos: bool,interest_res_scaled: u256,leverage: u256,asset_denom: u256,reserve_chain: String,reserve_provider: String,reserve_token: String,): u256 {
        let rmeta = TokensMetadata::get_coin_metadata_by_symbol(copy reserve_token);
        let rprice = (TokensMetadata::get_coin_metadata_price(&rmeta) as u256);
        let rdenom = (TokensMetadata::get_coin_metadata_denom(&rmeta) as u256);
        if (rprice == 0 || rdenom == 0 || asset_denom == 0) {
            return 0
        };

        let gross_res_scaled = ((gross_raw * rdenom) / (asset_denom * rprice)) * SCALE_1E18;
        let (net_res_scaled, net_is_profit) = combine_signed(gross_res_scaled, gross_pos, interest_res_scaled, false);

        if (net_res_scaled == 0) {
            return 0
        };

        
        

        if (net_is_profit) {
            let profit_fee_res_scaled = compute_profit_fee(net_res_scaled, leverage);
            let payout_res_scaled = if (net_res_scaled > profit_fee_res_scaled) {
                net_res_scaled - profit_fee_res_scaled
            } else {
                0
            };

            if (payout_res_scaled > 0) {
                Liquidity::record_perp_profit(
                    shared, reserve_token, reserve_chain, reserve_provider, payout_res_scaled, Liquidity::give_permission(&perms.liquidity)
                );
            };
            profit_fee_res_scaled
        } else {
            let absorbed = Liquidity::absorb_perp_loss(
                copy shared, copy reserve_token, copy reserve_chain, copy reserve_provider, net_res_scaled, Liquidity::give_permission(&perms.liquidity)
            );
            if (net_res_scaled > absorbed) {
                let shortfall = net_res_scaled - absorbed;
                Margin::add_perp_debt(
                    shared, user, reserve_token, reserve_chain, reserve_provider, shortfall, Margin::give_permission(&perms.margin)
                );
            };
            0
        }
    }

    fun migrate_position_reserve(signer: &signer,perms: &Permissions,position: &mut Position,shared: String,user: vector<u8>,asset_name: String,new_reserve_chain: String,new_reserve_provider: String,new_reserve_token: String,) {
        // Read fields into locals (copy only works on locals, not field paths)
        let old_token = position.reserve_token;
        let old_chain = position.reserve_chain;
        let old_provider = position.reserve_provider;

        // Try absorbing accrued interest in the old vault, convert any remainder to the new reserve token
        if (position.accrued_interest > 0) {
            let absorbed = Liquidity::absorb_perp_loss(
                copy shared, copy old_token, copy old_chain, copy old_provider,
                position.accrued_interest,
                Liquidity::give_permission(&perms.liquidity)
            );
            let rem_old = if (position.accrued_interest > absorbed) { position.accrued_interest - absorbed } else { 0 };
            if (rem_old > 0 && old_token != new_reserve_token) {
                let o_meta = TokensMetadata::get_coin_metadata_by_symbol(copy old_token);
                let o_price = (TokensMetadata::get_coin_metadata_price(&o_meta) as u256);
                let o_denom = (TokensMetadata::get_coin_metadata_denom(&o_meta) as u256);
                let n_meta = TokensMetadata::get_coin_metadata_by_symbol(copy new_reserve_token);
                let n_price = (TokensMetadata::get_coin_metadata_price(&n_meta) as u256);
                let n_denom = (TokensMetadata::get_coin_metadata_denom(&n_meta) as u256);
                position.accrued_interest = if (o_denom > 0 && n_price > 0) {
                    (rem_old * o_price * n_denom) / (o_denom * n_price)
                } else { 0 };
            } else {
                position.accrued_interest = rem_old;
            };
        };

        if (position.reserved_amount > 0) {
            let req_u64 = ((position.reserved_amount / SCALE_1E18) as u64);
            if (req_u64 > 0) {
                Market::p_virtual_repay(
                    signer, copy shared, copy user,
                    copy old_token, copy old_chain, copy old_provider,
                    req_u64,
                    Market::give_permission(&perms.market),
                );
            };
            position.reserved_amount = 0;
        };

        if (position.leverage_borrowed_amount > 0) {
            Liquidity::remove_perp_leverage_borrow(
                old_token, old_chain, old_provider,
                position.leverage_borrowed_amount,
                Liquidity::give_permission(&perms.liquidity)
            );
            position.leverage_borrowed_amount = 0;
        };

        position.reserve_chain = copy new_reserve_chain;
        position.reserve_provider = copy new_reserve_provider;
        position.reserve_token = copy new_reserve_token;
        position.borrow_index_snapshot = Liquidity::accrue_perp_borrow_index(copy new_reserve_token, copy new_reserve_chain, copy new_reserve_provider);

        let meta = TokensMetadata::get_coin_metadata_by_symbol(asset_name);
        let asset_price = (TokensMetadata::get_coin_metadata_price(&meta) as u256);
        let asset_denom = (TokensMetadata::get_coin_metadata_denom(&meta) as u256);

        let (new_res_target, new_lev_target) = compute_reserve_and_leverage_targets(
            (position.size as u256), asset_price, asset_denom, (position.leverage as u256), copy new_reserve_token
        );
assert_vault_liquidity(copy new_reserve_token, copy new_reserve_chain, copy new_reserve_provider, new_res_target);
        position.reserved_amount = if (new_res_target > 0) {
            let req_u64 = ((new_res_target / SCALE_1E18) as u64);
            if (req_u64 > 0) {
                Market::p_virtual_borrow(
                    signer, shared, user,
                    copy new_reserve_token, copy new_reserve_chain, copy new_reserve_provider,
                    req_u64,
                    Market::give_permission(&perms.market),
                )
            } else { 0 }
        } else { 0 };

        position.leverage_borrowed_amount = new_lev_target;
        if (new_lev_target > 0) {
            Liquidity::add_perp_leverage_borrow(
                new_reserve_token, new_reserve_chain, new_reserve_provider, new_lev_target,
                Liquidity::give_permission(&perms.liquidity)
            );
        };
    }

   fun adjust_same_vault_borrows(signer: &signer,perms: &Permissions,position: &mut Position,shared: String,user: vector<u8>,new_reserved_target: u256,new_lev_target: u256,) {
    let r_token = position.reserve_token;
    let r_chain = position.reserve_chain;
    let r_provider = position.reserve_provider;

if (new_reserved_target > position.reserved_amount) {
        let delta_scaled = new_reserved_target - position.reserved_amount;
        assert_vault_liquidity(copy r_token, copy r_chain, copy r_provider, delta_scaled);
        let delta_u64 = ((delta_scaled / SCALE_1E18) as u64);
        if (delta_u64 > 0) {
            let actual = Market::p_virtual_borrow(
                signer, copy shared, copy user,
                copy r_token, copy r_chain, copy r_provider,
                delta_u64, Market::give_permission(&perms.market),
            );
            position.reserved_amount = position.reserved_amount + actual;
        };
    } else if (position.reserved_amount > new_reserved_target) {
        let delta_u64 = (((position.reserved_amount - new_reserved_target) / SCALE_1E18) as u64);
        if (delta_u64 > 0) {
            let actual = Market::p_virtual_repay(
                signer, copy shared, copy user,
                copy r_token, copy r_chain, copy r_provider,
                delta_u64, Market::give_permission(&perms.market),
            );
            if (actual >= position.reserved_amount) {
                position.reserved_amount = 0;
            } else {
                position.reserved_amount = position.reserved_amount - actual;
            };
        };
    };
    if (new_lev_target > position.leverage_borrowed_amount) {
        let delta = new_lev_target - position.leverage_borrowed_amount;
        Liquidity::add_perp_leverage_borrow(
            r_token, r_chain, r_provider,
            delta, Liquidity::give_permission(&perms.liquidity),
        );
        position.leverage_borrowed_amount = new_lev_target;
    } else if (position.leverage_borrowed_amount > new_lev_target) {
        let delta = position.leverage_borrowed_amount - new_lev_target;
        Liquidity::remove_perp_leverage_borrow(
            r_token, r_chain, r_provider,
            delta, Liquidity::give_permission(&perms.liquidity),
        );
        position.leverage_borrowed_amount = new_lev_target;
    };
    }

    fun accrue_position_interest(position: &mut Position, now: u64) {
        if (position.size > 0) {
            let current_idx = Liquidity::accrue_perp_borrow_index(
                copy position.reserve_token, copy position.reserve_chain, copy position.reserve_provider
            );
            if (current_idx > position.borrow_index_snapshot) {
                let principal = position.reserved_amount + position.leverage_borrowed_amount;
                if (principal > 0) {
                    let delta = (principal * (current_idx - position.borrow_index_snapshot)) / SCALE_1E18;
                    position.accrued_interest = position.accrued_interest + delta;
                };
            };
            position.borrow_index_snapshot = current_idx;
        };
        position.last_update = now;
    }

    fun compute_pending_interest(position: &Position, _now: u64): u256 {
        if (position.size == 0) { return 0 };
        let principal = position.reserved_amount + position.leverage_borrowed_amount;
        if (principal == 0) { return 0 };

        let current_idx = Liquidity::get_perp_borrow_index(
            copy position.reserve_token, copy position.reserve_chain, copy position.reserve_provider
        );
        if (current_idx <= position.borrow_index_snapshot) { return 0 };
        (principal * (current_idx - position.borrow_index_snapshot)) / SCALE_1E18
    }

    fun compute_used_margin_usd(size: u256, price: u256, asset_denom: u256, leverage: u256): u256 {
        if (size == 0 || leverage == 0 || asset_denom == 0) { return 0 };
        (size * price * 100 * SCALE_1E18) / (asset_denom * leverage)
    }

    fun assert_vault_liquidity(
        token: String,
        chain: String,
        provider: String,
        needed_scaled: u256
    ) {
        if (needed_scaled == 0) { return };
        let (avail_liquidity, _, total_deposited, _, _, _, _, _, _, _, _, _, _, _) =
            Liquidity::return_raw_vault(token, chain, provider);
        assert!(total_deposited > 0 && avail_liquidity >= needed_scaled, ERROR_INSUFFICIENT_VAULT_LIQUIDITY);
    }

    fun compute_reserve_and_leverage_targets(position_size: u256,asset_price: u256,asset_denom: u256,leverage: u256,reserve_token: String,): (u256, u256) {
        if (position_size == 0 || leverage < 100 || asset_denom == 0) { return (0, 0) };

        let rmeta = TokensMetadata::get_coin_metadata_by_symbol(reserve_token);
        let rprice = (TokensMetadata::get_coin_metadata_price(&rmeta) as u256);
        let rdenom = (TokensMetadata::get_coin_metadata_denom(&rmeta) as u256);
        if (rprice == 0 || rdenom == 0) { return (0, 0) };

        let pos_in_reserve_9dec = (position_size * asset_price * rdenom) / (asset_denom * rprice);

        let (_, gas_ratio, _) = Gas::return_gas_values();
        let min_ratio = (Gas::get_minimum_perp_reserve_ratio() as u256);
        let ratio_e6 = if (gas_ratio > min_ratio) { gas_ratio } else { min_ratio };

        let reserved_9dec = (pos_in_reserve_9dec * ratio_e6) / 1_000_000;
        let lev_9dec = (pos_in_reserve_9dec * leverage) / 100;

        (reserved_9dec * SCALE_1E18, lev_9dec * SCALE_1E18)
    }

    fun compute_profit_fee(profit: u256, leverage: u256): u256 {
        if (profit == 0 || leverage == 0) { return 0 };
        let base_rate = base_profit_fee_rate();
        let fee = (profit * base_rate * leverage) / (RATE_SCALE_1E8 * 100);
        if (fee > profit) { profit } else { fee }
    }

    fun clear_position_fields(position: &mut Position) {
        position.owner = vector::empty<u8>();
        position.size = 0;
        position.leverage = 0;
        position.entry_price = 0;
        position.last_update = 0;
        position.last_user_action = 0;
        position.long_funding_index = 0;
        position.short_funding_index = 0;
        position.accrued_funding = 0;
        position.accrued_funding_is_profit = true;
        position.accrued_interest = 0;
        position.used_margin_usd = 0;
        position.reserve_chain = utf8(b"");
        position.reserve_provider = utf8(b"");
        position.reserve_token = utf8(b"");
        position.reserved_amount = 0;
        position.leverage_borrowed_amount = 0;
        position.clear_position_fields = 0;
    }

    fun calculate_funding_pnl(is_long: bool,notional: u256,pos_long_idx: u128,pos_short_idx: u128,asset_long_idx: u128,asset_short_idx: u128): (u256, bool) {
        let long_diff = if (asset_long_idx > pos_long_idx) { ((asset_long_idx - pos_long_idx) as u256) } else { 0 };
        let short_diff = if (asset_short_idx > pos_short_idx) { ((asset_short_idx - pos_short_idx) as u256) } else { 0 };
        let scale = (FUNDING_SCALE as u256);

        let (earned, paid) = if (is_long) {
            ((notional * short_diff) / scale, (notional * long_diff) / scale)
        } else {
            ((notional * long_diff) / scale, (notional * short_diff) / scale)
        };

        if (earned >= paid) { (earned - paid, true) } else { (paid - earned, false) }
    }

    fun combine_signed(a: u256, a_pos: bool, b: u256, b_pos: bool): (u256, bool) {
        if (a_pos == b_pos) {
            (a + b, a_pos)
        } else if (a >= b) {
            (a - b, a_pos)
        } else {
            (b - a, b_pos)
        }
    }

    fun update_asset_leverage(asset: &mut Asset, size_delta: u256, leverage: u64, perp_type: u8, is_increase: bool) {
        let is_long = perp_type == 1;
        if (is_increase) {
            if (is_long) { asset.longs = asset.longs + size_delta; }
            else { asset.shorts = asset.shorts + size_delta; };
        } else {
            if (is_long) {
                asset.longs = if (asset.longs > size_delta) asset.longs - size_delta else 0;
            } else {
                asset.shorts = if (asset.shorts > size_delta) asset.shorts - size_delta else 0;
            };
        };
        if (leverage > 0) asset.leverage = (leverage as u32);
    }

    fun find_position(shared: String, name: String, user_book: &mut UserBook): &mut Position {
        if (!table::contains(&user_book.book, shared)) {
            table::add(&mut user_book.book, copy shared, map::new<String, Position>());
        };
        let user_map = table::borrow_mut(&mut user_book.book, shared);

        if (!map::contains_key(user_map, &name)) {
            map::upsert(user_map, copy name, Position {
                owner: vector::empty<u8>(),
                size: 0,
                entry_price: 0,
                isLong: false,
                leverage: 0,
                last_update: 0,
                last_user_action: 0,
                long_funding_index: 0,
                short_funding_index: 0,
                accrued_funding: 0,
                accrued_funding_is_profit: true,
                accrued_interest: 0,
                used_margin_usd: 0,
                reserve_chain: utf8(b""),
                reserve_provider: utf8(b""),
                reserve_token: utf8(b""),
                reserved_amount: 0,
                leverage_borrowed_amount: 0,
                borrow_index_snapshot: 0,
            });
        };
        map::borrow_mut(user_map, &name)
    }

    fun calculate_pnl(is_long: bool, entry_price: u256, exit_price: u256, size: u256): (u256, bool) {
        if (is_long) {
            if (exit_price >= entry_price) ((exit_price - entry_price) * size, true) else ((entry_price - exit_price) * size, false)
        } else {
            if (entry_price >= exit_price) ((entry_price - exit_price) * size, true) else ((exit_price - entry_price) * size, false)
        }
    }

    fun emit_position_event(
        validator: address,
        user: vector<u8>,
        shared: String,
        type: u8,
        size: u256,
        leverage: u64,
        assetName: String,
        price: u256,
        event_name: String,
        reserve_chain: String,
        reserve_provider: String,
        reserve_token: String,
        is_long: bool,
        fee: u256
    ) {
        let used_margin_event = if (leverage > 0) { (size * price * 100) / (leverage as u256) } else { 0 };
        let data = vector[
            Event::create_data_struct(utf8(b"validator"), utf8(b"string"), bcs::to_bytes(&validator)),
            Event::create_data_struct(utf8(b"user"), utf8(b"string"), bcs::to_bytes(&user)),
            Event::create_data_struct(utf8(b"shared"), utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(utf8(b"type"), utf8(b"string"), bcs::to_bytes(&type)),
            Event::create_data_struct(utf8(b"size"), utf8(b"u256"), bcs::to_bytes(&size)),
            Event::create_data_struct(utf8(b"leverage"), utf8(b"u64"), bcs::to_bytes(&leverage)),
            Event::create_data_struct(utf8(b"used_margin"), utf8(b"u256"), bcs::to_bytes(&used_margin_event)),
            Event::create_data_struct(utf8(b"asset"), utf8(b"string"), bcs::to_bytes(&assetName)),
            Event::create_data_struct(utf8(b"entry_price"), utf8(b"u256"), bcs::to_bytes(&price)),
            Event::create_data_struct(utf8(b"fee"), utf8(b"u256"), bcs::to_bytes(&fee)),
            Event::create_data_struct(utf8(b"reserve_chain"), utf8(b"string"), bcs::to_bytes(&reserve_chain)),
            Event::create_data_struct(utf8(b"reserve_provider"), utf8(b"string"), bcs::to_bytes(&reserve_provider)),
            Event::create_data_struct(utf8(b"reserve_token"), utf8(b"string"), bcs::to_bytes(&reserve_token)),
            Event::create_data_struct(utf8(b"is_long"), utf8(b"bool"), bcs::to_bytes(&is_long)),
        ];
        Event::emit_perps_event(event_name, data);
    }

// === VIEW FUNCTIONS === //
    fun empty_view_position(asset: String, price: u128, denom: u128): ViewPosition {
        ViewPosition {
            type_name: utf8(b""),
            last_update: 0,
            asset,
            used_margin: 0,
            usd_size: 0,
            size: 0,
            entry_price: 0,
            price: (price as u256),
            isLong: false,
            leverage: 0,
            pnl: 0,
            is_profit: false,
            denom: (denom as u256),
            profit_fee: 0,
            accrued_interest: 0,
            reserve_chain: utf8(b""),
            reserve_provider: utf8(b""),
            reserve_token: utf8(b""),
            reserved_amount: 0,
            leverage_borrowed_amount: 0,
        }
    }

    fun build_view_position(asset: String, position: &Position, asset_ref: &Asset): ViewPosition {
        let meta = TokensMetadata::get_coin_metadata_by_symbol(copy asset);
        let price = (TokensMetadata::get_coin_metadata_price(&meta) as u256);
        let denom = (TokensMetadata::get_coin_metadata_denom(&meta) as u256);
        let usd_size = (position.size as u256) * (position.entry_price as u256);

        let (price_pnl, price_pos) = estimate_pnl(position, price);
        let (f_amt, f_pos) = calculate_funding_pnl(
            position.isLong, usd_size,
            position.long_funding_index, position.short_funding_index,
            asset_ref.long_funding_index, asset_ref.short_funding_index
        );
        let (p1, p1_pos) = combine_signed(price_pnl, price_pos, f_amt, f_pos);
        let (gross_raw, gross_pos) = combine_signed(p1, p1_pos, position.accrued_funding, position.accrued_funding_is_profit);

        let total_interest_res_scaled = position.accrued_interest + compute_pending_interest(position, timestamp::now_seconds());
        let interest_raw = if (position.size > 0 && denom > 0) {
            let rmeta = TokensMetadata::get_coin_metadata_by_symbol(position.reserve_token);
            let rprice = (TokensMetadata::get_coin_metadata_price(&rmeta) as u256);
            let rdenom = (TokensMetadata::get_coin_metadata_denom(&rmeta) as u256);
            if (rdenom > 0) {
                ((total_interest_res_scaled / SCALE_1E18) * rprice * denom) / rdenom
            } else { 0 }
        } else { 0 };

        let (net_pnl, is_profit) = combine_signed(gross_raw, gross_pos, interest_raw, false);
        let est_profit_fee = if (is_profit && net_pnl > 0) {
            compute_profit_fee(net_pnl, (position.leverage as u256))
        } else { 0 };

        ViewPosition {
            type_name: if (position.isLong) utf8(b"long") else utf8(b"short"),
            last_update: position.last_update,
            asset,
            used_margin: if (position.leverage > 0) (usd_size * 100) / (position.leverage as u256) else 0,
            usd_size,
            size: position.size,
            entry_price: position.entry_price,
            price,
            isLong: position.isLong,
            leverage: position.leverage,
            pnl: net_pnl,
            is_profit,
            denom,
            profit_fee: est_profit_fee,
            accrued_interest: interest_raw,
            reserve_chain: position.reserve_chain,
            reserve_provider: position.reserve_provider,
            reserve_token: position.reserve_token,
            reserved_amount: position.reserved_amount,
            leverage_borrowed_amount: position.leverage_borrowed_amount,
        }
    }

    fun build_view_market(asset: String, asset_ref: &Asset): ViewAsset {
        let meta = TokensMetadata::get_coin_metadata_by_symbol(copy asset);
        let price = TokensMetadata::get_coin_metadata_price(&meta);
        let denom = TokensMetadata::get_coin_metadata_denom(&meta);

        ViewAsset {
            funding: asset_ref.funding,
            asset: asset_ref.asset,
            shorts: asset_ref.shorts,
            longs: asset_ref.longs,
            long_funding_index: asset_ref.long_funding_index,
            short_funding_index: asset_ref.short_funding_index,
            oi: (asset_ref.shorts + asset_ref.longs) * (price as u256),
            leverage: asset_ref.leverage,
            utilization: 0,
            price: (price as u128),
            denom: (denom as u128),
        }
    }

    #[view]
    public fun get_position(asset: String, shared: String): ViewPosition acquires UserBook, AssetBook {
        let user_book = borrow_global<UserBook>(@dev);
        if (!table::contains(&user_book.book, copy shared)) {
            let meta = TokensMetadata::get_coin_metadata_by_symbol(copy asset);
            return empty_view_position(asset, (TokensMetadata::get_coin_metadata_price(&meta) as u128), (TokensMetadata::get_coin_metadata_denom(&meta) as u128))
        };
        let user_map = table::borrow(&user_book.book, shared);
        if (!map::contains_key(user_map, &asset)) {
            let meta = TokensMetadata::get_coin_metadata_by_symbol(copy asset);
            return empty_view_position(asset, (TokensMetadata::get_coin_metadata_price(&meta) as u128), (TokensMetadata::get_coin_metadata_denom(&meta) as u128))
        };

        let position = map::borrow(user_map, &asset);
        let asset_book = borrow_global<AssetBook>(@dev);
        let asset_ref = map::borrow(&asset_book.book, &asset);

        build_view_position(asset, position, asset_ref)
    }

    #[view]
    public fun get_market(asset: String): ViewAsset acquires AssetBook {
        let asset_book = borrow_global<AssetBook>(@dev);
        let asset_ref = map::borrow(&asset_book.book, &asset);
        build_view_market(asset, asset_ref)
    }

    #[view]
    public fun get_all_positions(shared: String): vector<ViewPosition> acquires Markets, UserBook, AssetBook {
        let user_book = borrow_global<UserBook>(@dev);
        let result = vector::empty<ViewPosition>();
        if (!table::contains(&user_book.book, copy shared)) return result;

        let markets = borrow_global<Markets>(@dev);
        let asset_book = borrow_global<AssetBook>(@dev);
        let user_map = table::borrow(&user_book.book, shared);

        let i = 0;
        let len = vector::length(&markets.list);
        while (i < len) {
            let asset = *vector::borrow(&markets.list, i);
            if (map::contains_key(user_map, &asset)) {
                let position = map::borrow(user_map, &asset);
                if (position.size > 0) {
                    let asset_ref = map::borrow(&asset_book.book, &asset);
                    vector::push_back(&mut result, build_view_position(asset, position, asset_ref));
                }
            };
            i = i + 1;
        };
        result
    }

    #[view]
    public fun get_all_markets(): vector<ViewAsset> acquires Markets, AssetBook {
        let markets = borrow_global<Markets>(@dev);
        let asset_book = borrow_global<AssetBook>(@dev);
        let result = vector::empty<ViewAsset>();

        let i = 0;
        let len = vector::length(&markets.list);
        while (i < len) {
            let asset = *vector::borrow(&markets.list, i);
            let asset_ref = map::borrow(&asset_book.book, &asset);
            vector::push_back(&mut result, build_view_market(asset, asset_ref));
            i = i + 1;
        };
        result
    }

    #[view]
    public fun min_usd_size(): u256 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraPerps"), utf8(b"MIN_USD_SIZE_PER_TRADE"))) as u256
    }

    #[view]
    public fun min_token_size(): u256 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraPerps"), utf8(b"MIN_TOKEN_SIZE_PER_TRADE"))) as u256
    }

    #[view]
    public fun base_profit_fee_rate(): u256 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraPerps"), utf8(b"BASE_PROFIT_FEE_RATE"))) as u256
    }

    #[view]
    public fun zombie_grace_seconds(): u64 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraPerps"), utf8(b"ZOMBIE_GRACE_SECONDS")))
    }

    #[view]
    public fun zombie_bankruptcy_threshold_bps(): u256 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraPerps"), utf8(b"ZOMBIE_BANKRUPTCY_THRESHOLD_BPS"))) as u256
    }

    #[view]
    public fun experience_for_action(): u256 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraRanks"), utf8(b"POINTS_PER_PERP_ACTION"))) as u256
    }

    fun ensure_safety(token: String, amount: u256, reserve_chain: String, _reserve_provider: String, reserve_token: String) {
        assert!(amount >= min_token_size(), ERROR_SIZE_TOO_SMALL);
        assert!(TokensMetadata::getValue(token, amount) >= min_usd_size(), ERROR_USD_SIZE_TOO_SMALL);
        ChainTypes::ensure_valid_chain_name(reserve_chain);
        TokensTypes::ensure_valid_token_nick_name(reserve_token);
    }

    public fun estimate_pnl(position: &Position, current_price: u256): (u256, bool) {
        if (position.size == 0) return (0, true);
        calculate_pnl(position.isLong, (position.entry_price as u256), current_price, (position.size as u256))
    }
}