module dev::QiaraPerpsV88 {
    use std::signer;
    use std::string::{Self as String, String, utf8};
    use std::vector;
    use std::table;
    use std::timestamp;
    use std::bcs;
    use aptos_std::simple_map::{Self as map, SimpleMap as Map};
    use aptos_framework::account;

    use dev::QiaraMarginV97::{Self as Margin, Access as MarginAccess};
    use dev::QiaraRanksV97::{Self as Ranks, Access as RanksAccess};
    use event::QiaraEventV1::{Self as Event};
    use dev::QiaraTokensMetadataV97::{Self as TokensMetadata, Access as TokensMetadataAccess};

    use dev::QiaraSharedV18::{Self as Shared, Access as SharedAccess};
    use dev::QiaraVaultsV121::{Self as Market, Access as MarketAccess};
    use dev::QiaraTokenVaultsV119::{Self as TokenVaults, Access as TokenVaultsAccess};

    use dev::QiaraLiquidityV119::{Self as Liquidity, Access as LiquidityAccess};

    use dev::QiaraStorageV26::{Self as storage};
    use dev::QiaraCapabilitiesV26::{Self as capabilities};

    use dev::QiaraChainTypesV97::{Self as ChainTypes};
    use dev::QiaraTokenTypesV97::{Self as TokensTypes};

    use dev::QiaraGasV16::{Self as Gas, Access as GasAccess};
    use dev::QiaraPerpsOrdersV88::{Self as Orders};

// === ERRORS === //
    const ERROR_NOT_ADMIN: u64 = 1;
    const ERROR_LEVERAGE_TOO_LOW: u64 = 3;
    const ERROR_SENDER_DOESNT_MATCH_SIGNER: u64 = 4;
    const ERROR_ZERO_SIZE: u64 = 7;
    const ERROR_SIZE_TOO_SMALL: u64 = 8;
    const ERROR_USD_SIZE_TOO_SMALL: u64 = 9;
    const ERROR_NOT_AUTHORIZED_FOR_ORDER_EXECUTION: u64 = 10;
    const ERROR_PRICE_NOT_SETTLED: u64 = 11;

    const FUNDING_SCALE: u128 = 1_000_000_000_000;
    const MAX_FUNDING_APR: u256 = 100_000_000_000; // 10% APR at 100% skew (1e12 scale)
    const YEAR_SECONDS: u128 = 31_536_000;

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

/// === STRUCTS ===
    struct Permissions has key {
        margin: MarginAccess,
        metadata: TokensMetadataAccess,
        market: MarketAccess,
        gas: GasAccess,
        token_vaults: TokenVaultsAccess,
        shared: SharedAccess,
        ranks: RanksAccess,
        liquidity: LiquidityAccess
    }

    struct Funding has store, key, drop, copy {
        rate: u128,
        previous_rate: u128,
        is_positive: bool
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
    size: u128,
    entry_price: u128,
    isLong: bool,
    leverage: u32,
    last_update: u64,
    long_funding_index: u128,
    short_funding_index: u128,
    accrued_funding: u256,
    accrued_funding_is_profit: bool,
    reserve_chain: String,
    reserve_provider: String,
    reserve_token: String,
    reserved_amount: u256,   // 1e18-scaled, tracks current virtual_borrow contribution
    // (isRaw removed — perps always use vault.storage)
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
        profit_fee: u64,
        last_update: u64,
        accrued_interest: u256,
        reserve_chain: String,
        reserve_provider: String,
        reserve_token: String,
        reserved_amount: u256,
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

/// === INIT ===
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
                metadata: TokensMetadata::give_access(admin),
                token_vaults: TokenVaults::give_access(admin),
                shared: Shared::give_access(admin),
                liquidity: Liquidity::give_access(admin)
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

/// === CAPABILITY FUNCTIONS ===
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

/// === ENTRY FUNCTIONS ===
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

    public entry fun trade(signer: &signer, user: vector<u8>, shared: String, asset: String, size: u256, leverage: u64, isLong: bool, reserve_chain: String, reserve_provider: String, reserve_token: String) acquires UserBook, AssetBook, Permissions {
        assert!(bcs::to_bytes(&signer::address_of(signer)) == user, ERROR_SENDER_DOESNT_MATCH_SIGNER);
        execute_trade(signer, @0x0, user, shared, asset, size, leverage, isLong, reserve_chain, reserve_provider, reserve_token);
    }

    public entry fun change_reserve(_signer: &signer, user: vector<u8>, shared: String, asset: String, new_reserve_chain: String, new_reserve_provider: String, new_reserve_token: String) acquires UserBook {
        change_reserve_internal(user, shared, asset, new_reserve_chain, new_reserve_provider, new_reserve_token);
    }

/// === PERMISSIONLESS INTERFACE ===
    public fun p_trade(validator: &signer, user: vector<u8>, shared: String, asset: String, size: u256, leverage: u64, isLong: bool, reserve_chain: String, reserve_provider: String, reserve_token: String, _perm: Permission) acquires UserBook, AssetBook, Permissions {
        execute_trade(signer, signer::address_of(validator), user, shared, asset, size, leverage, isLong, reserve_chain, reserve_provider, reserve_token);
    }

    public fun p_change_reserve(_validator: &signer, user: vector<u8>, shared: String, asset: String, new_reserve_chain: String, new_reserve_provider: String, new_reserve_token: String, _perm: Permission) acquires UserBook {
        change_reserve_internal(user, shared, asset, new_reserve_chain, new_reserve_provider, new_reserve_token);
    }

// === HELPER FUNCTIONS ===
    fun change_reserve_internal(user: vector<u8>, shared: String, asset: String, new_reserve_chain: String, new_reserve_provider: String, new_reserve_token: String) acquires UserBook {
        ChainTypes::ensure_valid_chain_name(new_reserve_chain);
        TokensTypes::ensure_valid_token_nick_name(new_reserve_token);
        Shared::assert_is_sub_owner(copy shared, copy user);

        let user_book = borrow_global_mut<UserBook>(@dev);
        let position = find_position(copy shared, copy asset, user_book);
        assert!(position.size > 0, ERROR_ZERO_SIZE);

        position.reserve_chain = copy new_reserve_chain;
        position.reserve_provider = copy new_reserve_provider;
        position.reserve_token = copy new_reserve_token;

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

fun execute_trade(
    signer: &signer,
    validator: address,
    user: vector<u8>, shared: String, asset: String,
    size: u256, leverage: u64, isLong: bool,
    reserve_chain: String, reserve_provider: String, reserve_token: String,
) acquires UserBook, AssetBook, Permissions {
    ensure_safety(copy asset, size, copy reserve_chain, copy reserve_provider, copy reserve_token);
    Shared::assert_is_sub_owner(shared, copy user);
    assert!(leverage >= 100, ERROR_LEVERAGE_TOO_LOW);
    assert!(size > 0, ERROR_ZERO_SIZE);

    let price = (TokensMetadata::get_coin_metadata_price(&TokensMetadata::get_coin_metadata_by_symbol(copy asset)) as u256);
    let usd_amount = TokensMetadata::getValue(copy asset, size);

    let perms = borrow_global<Permissions>(@dev);
    Gas::add_leverage(copy asset, leverage, usd_amount, Gas::give_permission(&perms.gas));

    let asset_book = borrow_global_mut<AssetBook>(@dev);
    let asset_ref = map::borrow_mut(&mut asset_book.book, &asset);
    let total_oi = asset_ref.shorts + asset_ref.longs;
    update_funding(asset_ref, timestamp::now_seconds());

    TokensMetadata::impact(copy asset, size, total_oi, isLong, TokensMetadata::give_permission(&perms.metadata));
    handle_gas_fee(perms, copy shared, copy user, copy asset);

    let user_book = borrow_global_mut<UserBook>(@dev);
    let position = find_position(copy shared, copy asset, user_book);

    let (size_diff_usd, is_profit, closed_size, close_entry_price) = calculate_position(
        validator, copy asset, copy user, copy shared, asset_ref, position,
        size, leverage, isLong, price,
        reserve_chain, reserve_provider, reserve_token,
    );

    if (closed_size > 0) {
        let min_ratio = (Gas::get_minimum_perp_reserve_ratio() as u256);
        let ratio = if (is_profit && size_diff_usd > 0) {
            let r = (size_diff_usd * 1_000_000) / (closed_size * close_entry_price);
            if (r < min_ratio) { min_ratio } else { r }
        } else {
            min_ratio
        };
        Gas::change_reserve_ratio(copy asset, ratio, closed_size, Gas::give_permission(&perms.gas));
    };

    handle_pnl(
        perms, signer, size_diff_usd, is_profit,
        copy user, copy shared,
        copy asset, copy reserve_chain, copy reserve_provider, copy reserve_token,
    );
}


    fun handle_gas_fee(perms: &Permissions, shared: String, user: vector<u8>, token: String): u256 {
        let (total_user_usd, _, _, _, _, _, _, _, _, _) = Margin::get_user_total_usd(shared);
        let (user_gas_index, _) = Shared::extract_raw_gas_relations(Shared::return_shared_ownership_new(shared));
        let (gas_fee, gas_index) = Gas::calculate_gas_fee_from_index(user_gas_index, total_user_usd);

        Shared::update_gas_index(shared, gas_index, Shared::give_permission(&perms.shared));
        Margin::remove_credit(shared, user, gas_fee, Margin::give_permission(&perms.margin));
        TokenVaults::fast_add_accumulated_rewards(token, gas_fee, TokenVaults::give_permission(&perms.token_vaults));
        gas_fee
    }

   fun calculate_position(
    validator: address, assetName: String, user: vector<u8>, shared: String,
    asset: &mut Asset, position: &mut Position,
    added_size: u256, leverage: u64, isLong: bool, price: u256,
    reserve_chain: String, reserve_provider: String, reserve_token: String,
): (u256, bool, u256, u256) acquires Permissions {
    let now = timestamp::now_seconds();
    let perp_type: u8 = if (isLong) { 1 } else { 2 };

    let perms = borrow_global<Permissions>(@dev);
    let liq_perm = Liquidity::give_permission(&perms.liquidity);
    let margin_perm = Margin::give_permission(&perms.margin);

    // ---- Case 1: Open New ----
    if (position.size == 0) {
        position.size = (added_size as u128);
        position.leverage = (leverage as u32);
        position.isLong = isLong;
        position.entry_price = (price as u128);
        position.last_update = now;
        position.long_funding_index = asset.long_funding_index;
        position.short_funding_index = asset.short_funding_index;
        position.accrued_funding = 0;
        position.accrued_funding_is_profit = true;
        position.reserve_chain = copy reserve_chain;
        position.reserve_provider = copy reserve_provider;
        position.reserve_token = copy reserve_token;

        let new_reserved = compute_reserved(added_size, (leverage as u256));
        position.reserved_amount = new_reserved;
        if (new_reserved > 0) {
            Liquidity::add_virtual_borrow(
                copy reserve_token, copy reserve_chain, copy reserve_provider,
                new_reserved, liq_perm,
            );
            Margin::add_virtual_borrow(
                copy shared, copy user,
                copy reserve_token, copy reserve_chain, copy reserve_provider,
                new_reserved, margin_perm,
            );
        };

        update_asset_leverage(asset, added_size, leverage, perp_type, true);
        emit_position_event(validator, user, shared, perp_type, added_size, leverage, assetName, price, utf8(b"Open Position"), reserve_chain, reserve_provider, reserve_token, isLong);
        return (0, true, 0, 0)
    };

    let curr_size = (position.size as u256);
    let curr_lev = (position.leverage as u256);
    let curr_price = (position.entry_price as u256);

    // ---- Case 2: Increase Size (same side) ----
    if (position.isLong == isLong) {
        let (f_amt, f_pos) = calculate_funding_pnl(
            position.isLong, curr_size * curr_price,
            position.long_funding_index, position.short_funding_index,
            asset.long_funding_index, asset.short_funding_index
        );
        let (new_acc_f, new_acc_f_pos) = combine_signed(position.accrued_funding, position.accrued_funding_is_profit, f_amt, f_pos);

        let new_size = curr_size + added_size;
        position.size = (new_size as u128);
        position.leverage = ((curr_size * curr_lev + added_size * (leverage as u256)) / new_size as u32);
        position.entry_price = ((curr_size * curr_price + added_size * price) / new_size as u128);
        position.last_update = now;
        position.long_funding_index = asset.long_funding_index;
        position.short_funding_index = asset.short_funding_index;
        position.accrued_funding = new_acc_f;
        position.accrued_funding_is_profit = new_acc_f_pos;
        position.reserve_chain = copy reserve_chain;
        position.reserve_provider = copy reserve_provider;
        position.reserve_token = copy reserve_token;

        // Reserve delta — both vault and Margin move together.
        let new_reserved = compute_reserved(new_size, (position.leverage as u256));
        if (new_reserved > position.reserved_amount) {
            let delta = new_reserved - position.reserved_amount;
            Liquidity::add_virtual_borrow(copy reserve_token, copy reserve_chain, copy reserve_provider, delta, liq_perm);
            Margin::add_virtual_borrow(copy shared, copy user, copy reserve_token, copy reserve_chain, copy reserve_provider, delta, margin_perm);
        } else if (new_reserved < position.reserved_amount) {
            let delta = position.reserved_amount - new_reserved;
            Liquidity::remove_virtual_borrow(copy reserve_token, copy reserve_chain, copy reserve_provider, delta, liq_perm);
            Margin::remove_virtual_borrow(copy shared, copy user, copy reserve_token, copy reserve_chain, copy reserve_provider, delta, margin_perm);
        };
        position.reserved_amount = new_reserved;

        update_asset_leverage(asset, added_size, leverage, perp_type, true);
        emit_position_event(validator, user, shared, perp_type, added_size, leverage, assetName, price, utf8(b"Add Size"), reserve_chain, reserve_provider, reserve_token, isLong);
        return (0, true, 0, 0)
    };

    let old_perp_type: u8 = if (position.isLong) { 1 } else { 2 };

    // ---- Case 3: Flip / Fully Close ----
    if (added_size >= curr_size) {
        let (pnl, is_profit) = calculate_pnl(position.isLong, curr_price, price, curr_size);
        let (f_amt, f_pos) = calculate_funding_pnl(
            position.isLong, curr_size * curr_price,
            position.long_funding_index, position.short_funding_index,
            asset.long_funding_index, asset.short_funding_index
        );
        let (p1, p1_pos) = combine_signed(pnl, is_profit, f_amt, f_pos);
        let (final_pnl, final_is_profit) = combine_signed(p1, p1_pos, position.accrued_funding, position.accrued_funding_is_profit);

        update_asset_leverage(asset, curr_size, (position.leverage as u64), old_perp_type, false);

        // Fully release old reservation before possibly opening the flip leg.
        if (position.reserved_amount > 0) {
            let old_res = position.reserved_amount;
            let old_chain = copy position.reserve_chain;
            let old_provider = copy position.reserve_provider;
            let old_token = copy position.reserve_token;
            Liquidity::remove_virtual_borrow(old_token, old_chain, old_provider, old_res, liq_perm);
            Margin::remove_virtual_borrow(copy shared, copy user, old_token, old_chain, old_provider, old_res, margin_perm);
            position.reserved_amount = 0;
        };

        let remaining_size = added_size - curr_size;
        if (remaining_size > 0) {
            position.size = (remaining_size as u128);
            position.leverage = (leverage as u32);
            position.isLong = isLong;
            position.entry_price = (price as u128);
            position.last_update = now;
            position.long_funding_index = asset.long_funding_index;
            position.short_funding_index = asset.short_funding_index;
            position.accrued_funding = 0;
            position.accrued_funding_is_profit = true;
            position.reserve_chain = copy reserve_chain;
            position.reserve_provider = copy reserve_provider;
            position.reserve_token = copy reserve_token;

            let flip_res = compute_reserved(remaining_size, (leverage as u256));
            position.reserved_amount = flip_res;
            if (flip_res > 0) {
                Liquidity::add_virtual_borrow(copy reserve_token, copy reserve_chain, copy reserve_provider, flip_res, liq_perm);
                Margin::add_virtual_borrow(copy shared, copy user, copy reserve_token, copy reserve_chain, copy reserve_provider, flip_res, margin_perm);
            };

            update_asset_leverage(asset, remaining_size, leverage, perp_type, true);
            emit_position_event(validator, user, shared, perp_type, added_size, leverage, assetName, price, utf8(b"Reduce & Flip Side"), reserve_chain, reserve_provider, reserve_token, isLong);
        } else {
            position.size = 0;
            position.leverage = 0;
            position.entry_price = 0;
            position.long_funding_index = 0;
            position.short_funding_index = 0;
            position.accrued_funding = 0;
            position.accrued_funding_is_profit = true;
            position.reserve_chain = utf8(b"");
            position.reserve_provider = utf8(b"");
            position.reserve_token = utf8(b"");
            position.reserved_amount = 0;

            emit_position_event(validator, user, shared, perp_type, added_size, leverage, assetName, price, utf8(b"Close"), reserve_chain, reserve_provider, reserve_token, isLong);
        };

        return (final_pnl, final_is_profit, curr_size, curr_price)
    };

    // ---- Case 4: Partial Close ----
    let (pnl, is_profit) = calculate_pnl(position.isLong, curr_price, price, added_size);
    let (f_amt, f_pos) = calculate_funding_pnl(
        position.isLong, added_size * curr_price,
        position.long_funding_index, position.short_funding_index,
        asset.long_funding_index, asset.short_funding_index
    );
    let acc_portion = position.accrued_funding * added_size / curr_size;
    position.accrued_funding = position.accrued_funding - acc_portion;

    let (p1, p1_pos) = combine_signed(pnl, is_profit, f_amt, f_pos);
    let (final_pnl, final_is_profit) = combine_signed(p1, p1_pos, acc_portion, position.accrued_funding_is_profit);

    position.size = ((curr_size - added_size) as u128);
    position.last_update = now;

    // Shrink reservation proportionally.
    let new_reserved = compute_reserved((position.size as u256), (position.leverage as u256));
    if (position.reserved_amount > new_reserved) {
        let delta = position.reserved_amount - new_reserved;
        Liquidity::remove_virtual_borrow(copy position.reserve_token, copy position.reserve_chain, copy position.reserve_provider, delta, liq_perm);
        Margin::remove_virtual_borrow(copy shared, copy user, copy position.reserve_token, copy position.reserve_chain, copy position.reserve_provider, delta, margin_perm);
    } else if (new_reserved > position.reserved_amount) {
        let delta = new_reserved - position.reserved_amount;
        Liquidity::add_virtual_borrow(copy position.reserve_token, copy position.reserve_chain, copy position.reserve_provider, delta, liq_perm);
        Margin::add_virtual_borrow(copy shared, copy user, copy position.reserve_token, copy position.reserve_chain, copy position.reserve_provider, delta, margin_perm);
    };
    position.reserved_amount = new_reserved;

    update_asset_leverage(asset, added_size, (position.leverage as u64), old_perp_type, false);
    emit_position_event(validator, user, shared, perp_type, added_size, leverage, assetName, price, utf8(b"Partial Close"), reserve_chain, reserve_provider, reserve_token, isLong);

    (final_pnl, final_is_profit, added_size, curr_price)
}


    /// Returns the 1e18-scaled virtual_borrow contribution for a position.
    ///
    /// Formula:
    ///   base        = position_size × min_reserve_ratio / 1e6
    ///   reserved    = base × leverage / 100        (leverage in bps: 100 = 1x)
    ///
    /// Higher leverage → higher reserved → higher annual fee (vault APR is
    /// charged on `virtual_borrowed`). The leverage multiplier is capped at
    /// `MAX_LEVERAGE_MULT` to keep utilization bounded.
    fun compute_reserved(position_size: u256, leverage: u256): u256 {
        if (position_size == 0 || leverage < 100) { return 0 };
        let ratio = (Gas::get_minimum_perp_reserve_ratio() as u256);
        let base_reserved = position_size * ratio / 1_000_000;
        let base_scaled = base_reserved * 1_000_000_000_000_000_000;
        base_scaled * mult / 100
}

    fun calculate_funding_pnl(
        is_long: bool,
        notional: u256,
        pos_long_idx: u128,
        pos_short_idx: u128,
        asset_long_idx: u128,
        asset_short_idx: u128
    ): (u256, bool) {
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
        if (!table::contains(&user_book.book, shared)) table::add(&mut user_book.book, copy shared, map::new<String, Position>());
        let user_map = table::borrow_mut(&mut user_book.book, shared);

        if (!map::contains_key(user_map, &name)) {
            map::upsert(user_map, copy name, Position {
                size: 0, entry_price: 0, isLong: false, leverage: 0, last_update: 0,
                long_funding_index: 0, short_funding_index: 0, accrued_funding: 0, accrued_funding_is_profit: true,
                reserve_chain: utf8(b""), reserve_provider: utf8(b""), reserve_token: utf8(b""),
                reserved_amount: 0,      // 🟢 NEW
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

    fun emit_position_event(validator: address, user: vector<u8>, shared: String, type: u8, size: u256, leverage: u64, assetName: String, price: u256, event_name: String, reserve_chain: String, reserve_provider: String, reserve_token: String, is_long: bool) {
        let data = vector[
            Event::create_data_struct(utf8(b"validator"), utf8(b"string"), bcs::to_bytes(&validator)),
            Event::create_data_struct(utf8(b"user"), utf8(b"string"), bcs::to_bytes(&user)),
            Event::create_data_struct(utf8(b"shared"), utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(utf8(b"type"), utf8(b"string"), bcs::to_bytes(&type)),
            Event::create_data_struct(utf8(b"size"), utf8(b"u256"), bcs::to_bytes(&size)),
            Event::create_data_struct(utf8(b"leverage"), utf8(b"u64"), bcs::to_bytes(&leverage)),
            Event::create_data_struct(utf8(b"used_margin"), utf8(b"u64"), bcs::to_bytes(&((size * price * 100) / (leverage as u256)))),
            Event::create_data_struct(utf8(b"asset"), utf8(b"string"), bcs::to_bytes(&assetName)),
            Event::create_data_struct(utf8(b"entry_price"), utf8(b"u256"), bcs::to_bytes(&price)),
            Event::create_data_struct(utf8(b"fee"), utf8(b"u256"), bcs::to_bytes(&0)),
            Event::create_data_struct(utf8(b"reserve_chain"), utf8(b"string"), bcs::to_bytes(&reserve_chain)),
            Event::create_data_struct(utf8(b"reserve_provider"), utf8(b"string"), bcs::to_bytes(&reserve_provider)),
            Event::create_data_struct(utf8(b"reserve_token"), utf8(b"string"), bcs::to_bytes(&reserve_token)),
            Event::create_data_struct(utf8(b"is_long"), utf8(b"bool"), bcs::to_bytes(&is_long)),
        ];
        Event::emit_perps_event(event_name, data);
    }

fun handle_pnl(
    perms: &Permissions,
    signer: &signer,
    pnl: u256,
    is_profit: bool,
    sub_owner: vector<u8>,
    shared: String,
    asset: String,
    reserve_chain: String,
    reserve_provider: String,
    reserve_token: String,
) acquires Permissions {
    if (pnl == 0) return;

    let margin_perm = Margin::give_permission(&perms.margin);
    let liq_perm    = Liquidity::give_permission(&perms.liquidity);

    if (is_profit) {
        Margin::add_credit(shared, sub_owner, pnl, margin_perm);
        Liquidity::record_perp_profit(
            signer, shared,
            reserve_token, reserve_chain, reserve_provider,
            pnl, liq_perm,
        );
    } else {
        Margin::remove_credit(shared, sub_owner, pnl, margin_perm);
        Liquidity::record_perp_loss(
            reserve_token, reserve_chain, reserve_provider,
            pnl, liq_perm,
        );
    };
}

// === VIEW FUNCTIONS ===
fun empty_view_position(asset: String, price: u128, denom: u128): ViewPosition {
    ViewPosition {
        type_name: utf8(b""), last_update: 0, asset, used_margin: 0, usd_size: 0,
        size: 0, entry_price: 0, price: (price as u256), isLong: false, leverage: 0,
        pnl: 0, is_profit: false, denom: (denom as u256), profit_fee: 0, accrued_interest: 0,
        reserve_chain: utf8(b""), reserve_provider: utf8(b""), reserve_token: utf8(b""),
        reserved_amount: 0,      // 🟢 NEW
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
        let (pnl, is_profit) = combine_signed(p1, p1_pos, position.accrued_funding, position.accrued_funding_is_profit);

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
            pnl,
            is_profit,
            denom,
            profit_fee: 0,
            accrued_interest: 0,
            reserve_chain: position.reserve_chain,
            reserve_provider: position.reserve_provider,
            reserve_token: position.reserve_token,
            reserved_amount: position.reserved_amount, // 🟢 NEW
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