module dev::QiaraLiquidityV125 {
    use std::signer;
    use std::timestamp;
    use std::vector;
    use std::bcs;
    use std::string::{Self as String, String, utf8};
    use std::table::{Self as table, Table};
    use aptos_std::simple_map::{Self as map, SimpleMap as Map};
    use aptos_std::string_utils::{Self as string_utils};
    use aptos_framework::fungible_asset::{Self, MintRef, BurnRef, Metadata, FungibleAsset, FungibleStore};
    use aptos_framework::dispatchable_fungible_asset;
    use aptos_framework::primary_fungible_store;
    use aptos_framework::object::{Self, Object};
    use aptos_framework::account;
    use aptos_framework::from_bcs;

    use dev::QiaraTokensMetadataV101::{Self as TokensMetadata};
    use dev::QiaraTokensCoreV101::{Self as TokensCore, Access as TokensCoreAccess};
    use dev::QiaraTokensTiersV101::{Self as TokensTiers};

    use dev::QiaraMarginV101::{Self as Margin, Access as MarginAccess};
    use dev::QiaraRanksV101::{Self as Points, Access as PointsAccess};
    use dev::QiaraBurnedQiaraV101::{Self as BurnedQiara, Access as BurnedQiaraAccess};
    use dev::QiaraSharedV18::{Self as Shared, Access as SharedAccess};
    use dev::QiaraChainTypesV101::{Self as ChainTypes};
    use dev::QiaraTokenTypesV101::{Self as TokensType};
    use dev::QiaraProviderTypesV101::{Self as ProviderTypes};
    use dev::QiaraStorageV26::{Self as storage};

// === ERRORS === //
    const ERROR_NOT_ADMIN: u64 = 1;
    const ERROR_WITHDRAW_LIMIT_EXCEEDED: u64 = 2;
    const ERROR_DURATION_MUST_BE_GREATER_THAN_ZERO: u64 = 5;
    const ERROR_INSUFFICIENT_BALANCE: u64 = 6;
    const ERROR_WEIGHTS_MUST_ADD_TO_100: u64 = 8;
    const ERROR_VAULT_ALREADY_EXISTS: u64 = 9;
    const ERROR_VAULT_DOES_NOT_EXIST: u64 = 10;
    const ERROR_PENDING_PERP_DEBT: u64 = 11;
    const ERROR_NO_PERP_DEBT: u64 = 12;
    const ERROR_LIQUIDATION_NOT_ELIGIBLE: u64 = 13;
    const ERROR_USER_INSUFFICIENT_LP_SHARES: u64 = 1001;
    const ERROR_VAULT_INSUFFICIENT_LIQUIDITY: u64 = 1002;

    const ADMIN: address = @dev;
    const SCALE_1E18: u256 = 1_000_000_000_000_000_000;
    const RATE_SCALE_1E8: u256 = 100_000_000;

    fun is_admin(caller: address): bool {
        let dao_address = account::create_resource_address(&@dev, b"QiaraDAO");
        caller == ADMIN || caller == dao_address
    }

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

    struct Permissions has key, store, drop {
        margin: MarginAccess,
        points: PointsAccess,
        tokens_core: TokensCoreAccess,
        shared_access: SharedAccess,
        burned_qiara: BurnedQiaraAccess,
    }

// === STRUCTS === //
    struct WithdrawTracker has key, store, copy, drop {
        day: u16,
        amount: u256,
        limit: u256,
    }

    struct Incentive has key, store, copy, drop {
        deployer: address,
        total_amount: u256,
        reward_rate: u256,
        deposit_weight: u256,
        borrow_weight: u256,
        period_finish: u64,
        last_update_time: u64,
        deposit_index: u128,
        borrow_index: u128,
    }

    struct Vault has key, store, copy, drop {
        total_shares: u256,
        total_borrowed: u256,
        total_deposited: u256,
        total_staked: u256,
        total_native_accumulated_rewards: u256,
        total_accumulated_interest: u256,
        total_staked_locked_fee: u256,
        virtual_borrowed: u256,              // Liquidity reserve from perps (affects utilization)
        virtual_deposited: u256,
        total_perp_leverage_borrowed: u256,  // Leverage-weighted perp notional (does NOT affect utilization)
        total_trader_profit_paid: u256,      // Cumulative net perp profits paid in LP shares
        total_trader_loss_captured: u256,    // Cumulative perp losses absorbed from losing traders / repayments
        storage: Object<FungibleStore>,
        raw_storage: Object<FungibleStore>,
        incentive: Incentive,
        w_tracker: WithdrawTracker,
        perp_borrow_index: u128,
        perp_index_last_update: u64,
        last_update: u64,
    }

    struct FullVault has key, store, copy, drop {
        vault: Vault,
        data: Data,
    }

    struct Data has key, store, copy, drop {
        utilization: u256,
        qiara_native_apr: u256,
        final_lend_rate: u256,
        final_borrow_rate: u256,
    }

    struct GlobalVault has key {
        balances: Table<String, Map<String, Map<String, Vault>>>,
    }

    struct LPCapabilities has store {
        mint_ref: MintRef,
        burn_ref: BurnRef,
        lp_metadata: Object<Metadata>,
        vault_extend_ref: object::ExtendRef,
    }

    struct GlobalLPCapabilities has key {
        caps: Table<address, LPCapabilities>,
    }

// === INIT === //
    fun init_module(admin: &signer) {
        if (!exists<GlobalVault>(@dev)) {
            move_to(admin, GlobalVault { balances: table::new<String, Map<String, Map<String, Vault>>>() });
        };
        if (!exists<GlobalLPCapabilities>(@dev)) {
            move_to(admin, GlobalLPCapabilities { caps: table::new<address, LPCapabilities>() });
        };
        if (!exists<Permissions>(@dev)) {
            move_to(admin, Permissions {
                shared_access: Shared::give_access(admin),
                margin: Margin::give_access(admin),
                points: Points::give_access(admin),
                tokens_core: TokensCore::give_access(admin),
                burned_qiara: BurnedQiara::give_access(admin),
            });
        };

        initialize_all_registered_vaults(admin);
    }

// === HELPERS === //
    fun non_user_storage_helper<T: key>(signer: &signer, obj: &Object<T>): String {
        let storage_address_bytes = string_utils::to_string(&object::object_address(obj));
        if (!Shared::assert_shared_storage(storage_address_bytes)) {
            Shared::create_non_user_shared_storage(signer, storage_address_bytes);
        };
        storage_address_bytes
    }

    fun get_vault_address(token: &String, chain: &String, provider: &String): address {
        let vault_seed = *String::bytes(token);
        vector::append(&mut vault_seed, *String::bytes(chain));
        vector::append(&mut vault_seed, *String::bytes(provider));
        account::create_resource_address(&@dev, vault_seed)
    }

    fun withdraw_lp_from_shared(
        shared: String,
        cap: &LPCapabilities,
        shared_perm: Shared::Permission,
        amount_u64: u64
    ): FungibleAsset {
        let shared_signer = Shared::get_shared_signer(shared, &shared_perm);
        let derived_address = Shared::return_shared_derived_address(shared);
        let shared_lp_store = Shared::ensure_shared_fungible_storage(shared, cap.lp_metadata, shared_perm);

        let primary_balance = primary_fungible_store::balance(derived_address, cap.lp_metadata);
        let custom_balance = fungible_asset::balance(shared_lp_store);
        assert!(primary_balance + custom_balance >= amount_u64, ERROR_USER_INSUFFICIENT_LP_SHARES);

        if (primary_balance >= amount_u64) {
            primary_fungible_store::withdraw(&shared_signer, cap.lp_metadata, amount_u64)
        } else if (custom_balance >= amount_u64) {
            fungible_asset::withdraw(&shared_signer, shared_lp_store, amount_u64)
        } else {
            let p_fa = primary_fungible_store::withdraw(&shared_signer, cap.lp_metadata, primary_balance);
            let rem = amount_u64 - primary_balance;
            let c_fa = fungible_asset::withdraw(&shared_signer, shared_lp_store, rem);
            fungible_asset::merge(&mut p_fa, c_fa);
            p_fa
        }
    }

// === ENTRY FUNCTIONS === //
    public entry fun initialize_vault(admin: &signer, token: String, chain: String, provider: String) acquires GlobalVault, GlobalLPCapabilities {
        assert!(is_admin(signer::address_of(admin)), ERROR_NOT_ADMIN);
        ProviderTypes::ensure_valid_provider(provider, chain);

        let vaults = borrow_global_mut<GlobalVault>(@dev);
        if (table::contains(&vaults.balances, token)) {
            let token_table = table::borrow(&vaults.balances, token);
            if (map::contains_key(token_table, &chain)) {
                let chain_map = map::borrow(token_table, &chain);
                assert!(!map::contains_key(chain_map, &provider), ERROR_VAULT_ALREADY_EXISTS);
            };
        };

        create_vault_internal(admin, vaults, token, chain, provider);
    }

    public entry fun initialize_all_registered_vaults(admin: &signer) acquires GlobalVault, GlobalLPCapabilities {
        assert!(signer::address_of(admin) == @dev, ERROR_NOT_ADMIN);

        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let providers_ref = ProviderTypes::return_all_providers();
        let provider_keys = map::keys(&providers_ref);
        let i = 0;
        let num_providers = vector::length(&provider_keys);

        while (i < num_providers) {
            let provider = *vector::borrow(&provider_keys, i);
            let chains_map = map::borrow(&providers_ref, &provider);
            let chain_keys = map::keys(chains_map);
            let j = 0;
            let num_chains = vector::length(&chain_keys);

            while (j < num_chains) {
                let chain = *vector::borrow(&chain_keys, j);
                let tokens = map::borrow(chains_map, &chain);
                let k = 0;
                let num_tokens = vector::length(tokens);

                while (k < num_tokens) {
                    let token = *vector::borrow(tokens, k);
                    create_vault_internal(admin, vaults, token, chain, provider);
                    k = k + 1;
                };
                j = j + 1;
            };
            i = i + 1;
        };
    }

    public entry fun add_incentive(
        signer: &signer,
        shared: String,
        amount: u256,
        token: String,
        chain: String,
        provider: String,
        duration_seconds: u64,
        deposit_weight: u256,
        borrow_weight: u256
    ) acquires GlobalVault, Permissions {
        Shared::assert_is_sub_owner(shared, bcs::to_bytes(&signer::address_of(signer)));
        assert!(duration_seconds > 0, ERROR_DURATION_MUST_BE_GREATER_THAN_ZERO);
        assert!(deposit_weight + borrow_weight == RATE_SCALE_1E8, ERROR_WEIGHTS_MUST_ADD_TO_100);
        assert!(amount > 0, ERROR_INSUFFICIENT_BALANCE);

        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);

        let fa_amount_u64 = ((amount / SCALE_1E18) as u64);
        assert!(fa_amount_u64 > 0, ERROR_INSUFFICIENT_BALANCE);

        let user_shared_store = Shared::ensure_shared_fungible_storage(
            shared,
            TokensCore::get_metadata(token),
            Shared::give_permission(&borrow_global<Permissions>(@dev).shared_access)
        );
        let fa_to_lock = TokensCore::withdraw(shared, user_shared_store, fa_amount_u64, chain);

        let storage_address_string = non_user_storage_helper(signer, &vault.storage);
        TokensCore::deposit(storage_address_string, vault.storage, fa_to_lock, chain);

        let current_time = timestamp::now_seconds();
        let last_applicable_time = if (current_time < vault.incentive.period_finish) { current_time } else { vault.incentive.period_finish };

        if (vault.incentive.period_finish != 0 && last_applicable_time > vault.incentive.last_update_time) {
            let elapsed = last_applicable_time - vault.incentive.last_update_time;
            let total_rewards_accrued = vault.incentive.reward_rate * (elapsed as u256);
            if (vault.total_shares > 0) {
                let deposit_rewards = (total_rewards_accrued * vault.incentive.deposit_weight) / RATE_SCALE_1E8;
                vault.incentive.deposit_index = vault.incentive.deposit_index + ((deposit_rewards * SCALE_1E18 / vault.total_shares) as u128);
            };
            if (vault.total_borrowed > 0) {
                let borrow_rewards = (total_rewards_accrued * vault.incentive.borrow_weight) / RATE_SCALE_1E8;
                vault.incentive.borrow_index = vault.incentive.borrow_index + ((borrow_rewards * SCALE_1E18 / vault.total_borrowed) as u128);
            };
        };

        if (vault.incentive.period_finish == 0) {
            vault.incentive = Incentive {
                deployer: signer::address_of(signer),
                total_amount: amount,
                reward_rate: amount / (duration_seconds as u256),
                deposit_weight,
                borrow_weight,
                period_finish: current_time + duration_seconds,
                last_update_time: current_time,
                deposit_index: vault.incentive.deposit_index,
                borrow_index: vault.incentive.borrow_index,
            };
        } else {
            let remaining_time = if (current_time < vault.incentive.period_finish) { vault.incentive.period_finish - current_time } else { 0 };
            let remaining_credits = vault.incentive.reward_rate * (remaining_time as u256);
            let combined_credits = remaining_credits + amount;

            vault.incentive.reward_rate = combined_credits / (duration_seconds as u256);
            vault.incentive.period_finish = current_time + duration_seconds;
            vault.incentive.last_update_time = current_time;
            vault.incentive.total_amount = vault.incentive.total_amount + amount;
            vault.incentive.deposit_weight = deposit_weight;
            vault.incentive.borrow_weight = borrow_weight;
            vault.incentive.deployer = signer::address_of(signer);
        };
    }

    /// Repays a user's outstanding `perp_debt` for `(token, chain, provider)` using real tokens
    /// from their shared fungible storage. Tokens enter `vault.storage` and increase
    /// `total_trader_loss_captured`, raising LP share price with 100% real asset backing.
    public entry fun repay_perp_debt(
        signer: &signer,
        shared: String,
        token: String,
        chain: String,
        provider: String,
        amount_u64: u64
    ) acquires GlobalVault, Permissions {
        let user_bytes = bcs::to_bytes(&signer::address_of(signer));
        Shared::assert_is_sub_owner(shared, user_bytes);

        let owed_scaled = Margin::get_user_perp_debt(shared, token, chain, provider);
        assert!(owed_scaled > 0, ERROR_NO_PERP_DEBT);

        let owed_u64 = ((owed_scaled / SCALE_1E18) as u64);
        if (owed_u64 == 0 && owed_scaled > 0) {
            owed_u64 = 1;
        };
        let actual_repay_u64 = if (amount_u64 > owed_u64) { owed_u64 } else { amount_u64 };
        assert!(actual_repay_u64 > 0, ERROR_INSUFFICIENT_BALANCE);

        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);
        let storage_address_string = non_user_storage_helper(signer, &vault.storage);

        let perms = borrow_global<Permissions>(@dev);
        let shared_perm = Shared::give_permission(&perms.shared_access);
        let user_store = Shared::ensure_shared_fungible_storage(shared, TokensCore::get_metadata(token), shared_perm);
        let fa = TokensCore::withdraw(shared, user_store, actual_repay_u64, chain);
        TokensCore::deposit(storage_address_string, vault.storage, fa, chain);

        let repaid_scaled = (actual_repay_u64 as u256) * SCALE_1E18;
        vault.total_trader_loss_captured = vault.total_trader_loss_captured + repaid_scaled;

        let clear_scaled = if (actual_repay_u64 >= owed_u64) { owed_scaled } else { repaid_scaled };
        Margin::remove_perp_debt(
            shared, user_bytes, token, chain, provider, clear_scaled,
            Margin::give_permission(&perms.margin)
        );
    }

    /// Liquidates an overdue or high-ratio `perp_debt` using the user's collateral LP shares:
    /// - Healthy collateral (`collateral >= debt * (1 + bonus)`): liquidator repays 100% of `repay`
    ///   and seizes `(1 + bonus)` worth of LP shares from `target_shared`.
    /// - Underwater collateral (`collateral < debt * (1 + bonus)`): liquidator seizes 100% of
    ///   `target_shared`'s LP shares in `collateral_vault`, pays `(1 - bonus)` (e.g., 95%)
    ///   of the seized value into `debt_vault`, and keeps the `bonus` (5%) spread.
    public entry fun liquidate_perp_debt(
        liquidator: &signer,
        liquidator_shared: String,
        target_shared: String,
        debt_token: String,
        debt_chain: String,
        debt_provider: String,
        collateral_token: String,
        collateral_chain: String,
        collateral_provider: String,
        max_repay_u64: u64
    ) acquires GlobalVault, GlobalLPCapabilities, Permissions {
        Shared::assert_is_sub_owner(liquidator_shared, bcs::to_bytes(&signer::address_of(liquidator)));
        assert!(max_repay_u64 > 0, ERROR_INSUFFICIENT_BALANCE);

        let debt_scaled = Margin::get_user_perp_debt(target_shared, debt_token, debt_chain, debt_provider);
        assert!(debt_scaled > 0, ERROR_NO_PERP_DEBT);

        let debt_since = Margin::get_user_perp_debt_since(target_shared);
        let grace_seconds = storage::expect_u64(storage::viewConstant(utf8(b"QiaraLiquidity"), utf8(b"PERP_DEBT_GRACE_SECONDS")));
        let threshold_bps = (storage::expect_u64(storage::viewConstant(utf8(b"QiaraLiquidity"), utf8(b"PERP_LIQUIDATION_THRESHOLD_BPS"))) as u256);
        let bonus_bps = (storage::expect_u64(storage::viewConstant(utf8(b"QiaraLiquidity"), utf8(b"PERP_LIQUIDATION_BONUS_BPS"))) as u256);

        let (total_dep_usd, _, _, _, _, _, _, _, _, _) = Margin::get_user_total_usd(target_shared);
        let total_debt_usd = Margin::get_user_perp_debt_usd(target_shared);
        let is_grace_expired = debt_since > 0 && timestamp::now_seconds() >= debt_since + grace_seconds;
        let is_over_threshold = total_dep_usd == 0 || (total_debt_usd * RATE_SCALE_1E8) >= (total_dep_usd * threshold_bps);
        assert!(is_grace_expired || is_over_threshold, ERROR_LIQUIDATION_NOT_ELIGIBLE);

        let target_lp_balance = get_shared_lp_balance(target_shared, collateral_token, collateral_chain, collateral_provider);
        assert!(target_lp_balance > 0, ERROR_INSUFFICIENT_BALANCE);

        let (coll_total_assets, coll_total_shares) = {
            let vaults_ro = borrow_global<GlobalVault>(@dev);
            let coll_vault = find_vault_ro(vaults_ro, &collateral_token, &collateral_chain, &collateral_provider);
            (get_total_assets(coll_vault), coll_vault.total_shares)
        };
        assert!(coll_total_assets > 0 && coll_total_shares > 0, ERROR_INSUFFICIENT_BALANCE);

        let target_coll_scaled = (((target_lp_balance as u256) * SCALE_1E18) * coll_total_assets) / coll_total_shares;

        let d_meta = TokensMetadata::get_coin_metadata_by_symbol(debt_token);
        let d_price = (TokensMetadata::get_coin_metadata_price(&d_meta) as u256);
        let d_denom = (TokensMetadata::get_coin_metadata_denom(&d_meta) as u256);

        let c_meta = TokensMetadata::get_coin_metadata_by_symbol(collateral_token);
        let c_price = (TokensMetadata::get_coin_metadata_price(&c_meta) as u256);
        let c_denom = (TokensMetadata::get_coin_metadata_denom(&c_meta) as u256);
        assert!(d_price > 0 && d_denom > 0 && c_price > 0 && c_denom > 0, ERROR_INSUFFICIENT_BALANCE);

        let max_repay_scaled = (max_repay_u64 as u256) * SCALE_1E18;
        let target_debt_scaled = if (max_repay_scaled < debt_scaled) { max_repay_scaled } else { debt_scaled };

        let debt_in_coll_scaled = (target_debt_scaled * d_price * c_denom) / (d_denom * c_price);
        let healthy_seize_coll_scaled = (debt_in_coll_scaled * (RATE_SCALE_1E8 + bonus_bps)) / RATE_SCALE_1E8;

        let seize_lp_u64: u64;
        let repay_debt_scaled: u256;

        if (target_coll_scaled >= healthy_seize_coll_scaled) {
            // Healthy collateral: liquidator pays 100% of target_debt_scaled, gets 100% + bonus
            let raw_seize_u64 = ((((healthy_seize_coll_scaled * coll_total_shares) / coll_total_assets) / SCALE_1E18) as u64);
            if (raw_seize_u64 == 0 && healthy_seize_coll_scaled > 0) {
                raw_seize_u64 = 1;
            };
            seize_lp_u64 = if (raw_seize_u64 > target_lp_balance) { target_lp_balance } else { raw_seize_u64 };
            repay_debt_scaled = target_debt_scaled;
        } else {
            // Underwater collateral: 95% / 5% rule — seize all collateral in this vault, pay (100% - bonus) to debt vault
            seize_lp_u64 = target_lp_balance;
            let seized_in_debt_scaled = (target_coll_scaled * c_price * d_denom) / (c_denom * d_price);
            let discounted = (seized_in_debt_scaled * (RATE_SCALE_1E8 - bonus_bps)) / RATE_SCALE_1E8;
            repay_debt_scaled = if (discounted > debt_scaled) { debt_scaled } else { discounted };
        };

        assert!(seize_lp_u64 > 0, ERROR_INSUFFICIENT_BALANCE);
        let actual_seized_coll_scaled = (((seize_lp_u64 as u256) * SCALE_1E18) * coll_total_assets) / coll_total_shares;

        let repay_u64 = ((repay_debt_scaled / SCALE_1E18) as u64);
        if (repay_u64 == 0 && repay_debt_scaled > 0) {
            repay_u64 = 1;
        };
        let actual_repay_scaled = (repay_u64 as u256) * SCALE_1E18;

        // 1. Liquidator pays real debt_token into debt_vault
        let perms = borrow_global<Permissions>(@dev);
        let shared_perm = Shared::give_permission(&perms.shared_access);

        if (repay_u64 > 0) {
            let vaults = borrow_global_mut<GlobalVault>(@dev);
            let debt_vault = find_vault(vaults, debt_token, debt_chain, debt_provider);
            let storage_address_string = non_user_storage_helper(liquidator, &debt_vault.storage);

            let liq_store = Shared::ensure_shared_fungible_storage(liquidator_shared, TokensCore::get_metadata(debt_token), shared_perm);
            let debt_fa = TokensCore::withdraw(liquidator_shared, liq_store, repay_u64, debt_chain);
            TokensCore::deposit(storage_address_string, debt_vault.storage, debt_fa, debt_chain);

            debt_vault.total_trader_loss_captured = debt_vault.total_trader_loss_captured + actual_repay_scaled;
        };

        // 2. Transfer seized LP shares from target_shared -> liquidator_shared & sync Margin deposits
        let coll_vault_address = get_vault_address(&collateral_token, &collateral_chain, &collateral_provider);
        let lp_caps = borrow_global<GlobalLPCapabilities>(@dev);
        let cap = table::borrow(&lp_caps.caps, coll_vault_address);

        let seized_lp_fa = withdraw_lp_from_shared(target_shared, cap, shared_perm, seize_lp_u64);
        let liq_lp_store = Shared::ensure_shared_fungible_storage(liquidator_shared, cap.lp_metadata, shared_perm);
        fungible_asset::deposit(liq_lp_store, seized_lp_fa);

        let margin_perm = Margin::give_permission(&perms.margin);
        Margin::p_remove_deposit(
            target_shared, collateral_token, collateral_chain, collateral_provider,
            actual_seized_coll_scaled, Margin::give_permission(&perms.margin)
        );
        Margin::p_add_deposit(
            liquidator_shared, collateral_token, collateral_chain, collateral_provider,
            actual_seized_coll_scaled, Margin::give_permission(&perms.margin)
        );


// 3. Clear target_shared's perp_debt
let debt_u64 = ((debt_scaled / SCALE_1E18) as u64);
let clear_scaled = if (repay_u64 >= debt_u64 && actual_repay_scaled >= debt_scaled) {
    debt_scaled
} else if (repay_u64 >= debt_u64 && (debt_scaled - actual_repay_scaled) < SCALE_1E18) {
    debt_scaled
} else {
    actual_repay_scaled
};
Margin::p_remove_perp_debt(
    target_shared, debt_token, debt_chain, debt_provider,
    clear_scaled, Margin::give_permission(&perms.margin)
);
    }

// === PERMISSIONED VAULT OPERATIONS === //
    public fun route_fee_to_pool(signer: &signer, token: String, chain: String, provider: String, fee_scaled: u256, _cap: Permission) acquires GlobalVault, Permissions {
        let fee_u64 = ((fee_scaled / SCALE_1E18) as u64);
        if (fee_u64 == 0) { return };

        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);

        let balance = fungible_asset::balance(vault.storage);
        if (fee_u64 > balance) { fee_u64 = balance; };
        if (fee_u64 == 0) { return };

        let storage_address_string = non_user_storage_helper(signer, &vault.storage);
        let fa = TokensCore::withdraw(storage_address_string, vault.storage, fee_u64, chain);

        BurnedQiara::add_fee(signer, token, chain, fa, BurnedQiara::give_permission(&borrow_global<Permissions>(@dev).burned_qiara));
    }

    public fun admin_accrue_rewards_from_lz(signer: &signer, token: String, chain: String, provider: String, yield: u64, _cap: Permission) acquires Permissions, GlobalVault {
        if (yield == 0) { return };
        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);
        let storage_address_string = non_user_storage_helper(signer, &vault.storage);

        let yield_fa = TokensCore::mint(token, chain, yield, TokensCore::give_permission(&borrow_global<Permissions>(@dev).tokens_core));
        TokensCore::deposit(storage_address_string, vault.storage, yield_fa, chain);

        let yield_scaled = (yield as u256) * SCALE_1E18;
        vault.total_native_accumulated_rewards = vault.total_native_accumulated_rewards + yield_scaled;
    }

    public fun deposit_token(signer: &signer, token: String, chain: String, provider: String, isRaw: bool, fa: FungibleAsset, _cap: Permission): FungibleAsset acquires GlobalVault, GlobalLPCapabilities {
        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);
        let storage_address_string = non_user_storage_helper(signer, &vault.storage);

        let deposit_amount = (fungible_asset::amount(&fa) as u256) * SCALE_1E18;
        let total_assets = get_total_assets(vault);
        let total_shares = vault.total_shares;

        let shares_to_mint = if (total_shares == 0 || total_assets == 0) {
            deposit_amount
        } else {
            (deposit_amount * total_shares) / total_assets
        };

        assert!(shares_to_mint > 0, ERROR_INSUFFICIENT_BALANCE);

        if (isRaw) {
            dispatchable_fungible_asset::deposit(vault.raw_storage, fa);
        } else {
            TokensCore::deposit(storage_address_string, vault.storage, fa, chain);
        };

        vault.total_deposited = vault.total_deposited + deposit_amount;

        let vault_address = get_vault_address(&token, &chain, &provider);
        let lp_caps = borrow_global<GlobalLPCapabilities>(@dev);
        let cap = table::borrow(&lp_caps.caps, vault_address);

        let shares_u64 = ((shares_to_mint / SCALE_1E18) as u64);
        assert!(shares_u64 > 0, ERROR_INSUFFICIENT_BALANCE);

        let shares_fa = fungible_asset::mint(&cap.mint_ref, shares_u64);
        vault.total_shares = vault.total_shares + (shares_u64 as u256) * SCALE_1E18;

        shares_fa
    }

    public fun withdraw_token(
        signer: &signer,
        shared: String,
        token: String,
        chain: String,
        provider: String,
        raw_scaled: u256,
        net_scaled: u256,
        isRaw: bool,
        _cap: Permission
    ) acquires GlobalVault, GlobalLPCapabilities, Permissions {
        assert!(!Margin::has_perp_debt(shared), ERROR_PENDING_PERP_DEBT);

        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);
        let storage_address_string = non_user_storage_helper(signer, &vault.storage);

        internal_daily_withdraw_limit(token, vault, raw_scaled);

        let total_assets = get_total_assets(vault);
        let total_shares = vault.total_shares;

        assert!(total_shares > 0, ERROR_INSUFFICIENT_BALANCE);
        assert!(total_assets > 0, ERROR_INSUFFICIENT_BALANCE);

        let shares_to_burn_scaled = (raw_scaled * total_shares) / total_assets;
        let shares_to_burn_u64 = ((shares_to_burn_scaled / SCALE_1E18) as u64);
        if (shares_to_burn_u64 == 0 && raw_scaled > 0) {
            shares_to_burn_u64 = 1;
        };
        shares_to_burn_scaled = (shares_to_burn_u64 as u256) * SCALE_1E18;
        if (shares_to_burn_scaled > total_shares) {
            shares_to_burn_scaled = total_shares;
        };

        assert!(shares_to_burn_u64 > 0, ERROR_INSUFFICIENT_BALANCE);

        let vault_address = get_vault_address(&token, &chain, &provider);
        let lp_caps = borrow_global<GlobalLPCapabilities>(@dev);
        let cap = table::borrow(&lp_caps.caps, vault_address);

        let shared_perm = Shared::give_permission(&borrow_global<Permissions>(@dev).shared_access);
        let shares_fa = withdraw_lp_from_shared(shared, cap, shared_perm, shares_to_burn_u64);
        fungible_asset::burn(&cap.burn_ref, shares_fa);

        reduce_vault_buckets_proportionally(vault, shares_to_burn_scaled, total_shares);
        vault.total_shares = total_shares - shares_to_burn_scaled;

        let net_amount_u64 = ((net_scaled / SCALE_1E18) as u64);
        if (net_amount_u64 == 0 && net_scaled > 0) {
            net_amount_u64 = 1;
        };
        let vault_balance = if (isRaw) {
            fungible_asset::balance(vault.raw_storage)
        } else {
            fungible_asset::balance(vault.storage)
        };
        assert!(vault_balance >= net_amount_u64, ERROR_VAULT_INSUFFICIENT_LIQUIDITY);

        if (isRaw) {
            let addr_str = TokensType::get_token_address_from_name(chain, token);
            let token_addr = string_to_address(&addr_str);

            if (object::object_exists<Metadata>(token_addr)) {
                let vault_signer = object::generate_signer_for_extending(&cap.vault_extend_ref);
                let underlying_fa = dispatchable_fungible_asset::withdraw(&vault_signer, vault.raw_storage, net_amount_u64);
                let real_metadata = object::address_to_object<Metadata>(token_addr);
                let shared_real_store = Shared::ensure_shared_fungible_storage(shared, real_metadata, shared_perm);
                dispatchable_fungible_asset::deposit(shared_real_store, underlying_fa);
            } else {
                let underlying_fa = TokensCore::withdraw(storage_address_string, vault.storage, net_amount_u64, chain);
                let shared_lp_store_token = Shared::ensure_shared_fungible_storage(shared, TokensCore::get_metadata(token), shared_perm);
                TokensCore::deposit(shared, shared_lp_store_token, underlying_fa, chain);
            }
        } else {
            let underlying_fa = TokensCore::withdraw(storage_address_string, vault.storage, net_amount_u64, chain);
            let shared_lp_store_token = Shared::ensure_shared_fungible_storage(shared, TokensCore::get_metadata(token), shared_perm);
            TokensCore::deposit(shared, shared_lp_store_token, underlying_fa, chain);
        };
    }

    fun reduce_vault_buckets_proportionally(vault: &mut Vault, burned_shares: u256, total_shares_before: u256) {
        if (total_shares_before == 0 || burned_shares >= total_shares_before) {
            vault.total_deposited = 0;
            vault.total_accumulated_interest = 0;
            vault.total_native_accumulated_rewards = 0;
            vault.total_staked_locked_fee = 0;
            vault.total_trader_loss_captured = 0;
            vault.total_trader_profit_paid = 0;
            return
        };

        vault.total_deposited = vault.total_deposited - ((vault.total_deposited * burned_shares) / total_shares_before);
        vault.total_accumulated_interest = vault.total_accumulated_interest - ((vault.total_accumulated_interest * burned_shares) / total_shares_before);
        vault.total_native_accumulated_rewards = vault.total_native_accumulated_rewards - ((vault.total_native_accumulated_rewards * burned_shares) / total_shares_before);
        vault.total_staked_locked_fee = vault.total_staked_locked_fee - ((vault.total_staked_locked_fee * burned_shares) / total_shares_before);
        vault.total_trader_loss_captured = vault.total_trader_loss_captured - ((vault.total_trader_loss_captured * burned_shares) / total_shares_before);
        vault.total_trader_profit_paid = vault.total_trader_profit_paid - ((vault.total_trader_profit_paid * burned_shares) / total_shares_before);
    }

    public fun borrow_token(signer: &signer, shared: String, token: String, chain: String, provider: String, amount: u256, _cap: Permission) acquires GlobalVault, Permissions {
        assert!(!Margin::has_perp_debt(shared), ERROR_PENDING_PERP_DEBT);

        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);
        let storage_address_string = non_user_storage_helper(signer, &vault.storage);

        let underlying_fa = TokensCore::withdraw(storage_address_string, vault.storage, ((amount / SCALE_1E18) as u64), chain);
        let user_shared_store_underlying = Shared::ensure_shared_fungible_storage(
            shared,
            TokensCore::get_metadata(token),
            Shared::give_permission(&borrow_global<Permissions>(@dev).shared_access)
        );
        TokensCore::deposit(shared, user_shared_store_underlying, underlying_fa, chain);
    }

    public fun add_deposit(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        vault.total_deposited = vault.total_deposited + value;
    }

    public fun remove_deposit(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        if (value > vault.total_deposited) {
            vault.total_deposited = 0;
        } else {
            vault.total_deposited = vault.total_deposited - value;
        };
    }

    public fun add_borrow(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        vault.total_borrowed = vault.total_borrowed + value;
    }

    public fun remove_borrow(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        if (value > vault.total_borrowed) {
            vault.total_borrowed = 0;
        } else {
            vault.total_borrowed = vault.total_borrowed - value;
        };
    }

    public fun add_virtual_borrow(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        vault.virtual_borrowed = vault.virtual_borrowed + value;
    }

    public fun remove_virtual_borrow(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        if (value > vault.virtual_borrowed) {
            vault.virtual_borrowed = 0;
        } else {
            vault.virtual_borrowed = vault.virtual_borrowed - value;
        };
    }

    public fun add_perp_leverage_borrow(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        vault.total_perp_leverage_borrowed = vault.total_perp_leverage_borrowed + value;
    }

    public fun remove_perp_leverage_borrow(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        if (value > vault.total_perp_leverage_borrowed) {
            vault.total_perp_leverage_borrowed = 0;
        } else {
            vault.total_perp_leverage_borrowed = vault.total_perp_leverage_borrowed - value;
        };
    }

    public fun add_virtual_deposit(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        vault.virtual_deposited = vault.virtual_deposited + value;
    }

    public fun remove_virtual_deposit(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        if (value > vault.virtual_deposited) {
            vault.virtual_deposited = 0;
        } else {
            vault.virtual_deposited = vault.virtual_deposited - value;
        };
    }

    public fun add_stake(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        vault.total_staked = vault.total_staked + value;
    }

    public fun remove_stake(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        if (value > vault.total_staked) {
            vault.total_staked = 0;
        } else {
            vault.total_staked = vault.total_staked - value;
        };
    }

    public fun add_staked_locked_fee(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        vault.total_staked_locked_fee = vault.total_staked_locked_fee + value;
    }

    public fun remove_staked_locked_fee(token: String, chain: String, provider: String, value: u256, _cap: Permission) acquires GlobalVault {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        if (value > vault.total_staked_locked_fee) {
            vault.total_staked_locked_fee = 0;
        } else {
            vault.total_staked_locked_fee = vault.total_staked_locked_fee - value;
        };
    }

    public fun add_accumulated_interest(signer: &signer, token: String, chain: String, provider: String, value: u256, _cap: Permission): u256 acquires GlobalVault, Permissions {
        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);
        let storage_address_string = non_user_storage_helper(signer, &vault.storage);

        let mint_amount = value / SCALE_1E18;
        let interest_fa = TokensCore::mint(
            token, chain, (mint_amount as u64),
            TokensCore::give_permission(&borrow_global<Permissions>(@dev).tokens_core)
        );
        TokensCore::deposit(storage_address_string, vault.storage, interest_fa, chain);

        vault.total_accumulated_interest = vault.total_accumulated_interest + value;
        value
    }

    public fun update_incentive_index(token: String, chain: String, provider: String, _cap: Permission) acquires GlobalVault {
        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);
        if (vault.incentive.period_finish == 0) {
            return
        };

        let current_time = timestamp::now_seconds();
        let last_applicable_time = if (current_time < vault.incentive.period_finish) {
            current_time
        } else {
            vault.incentive.period_finish
        };

        if (last_applicable_time > vault.incentive.last_update_time) {
            let elapsed = last_applicable_time - vault.incentive.last_update_time;
            let total_rewards_accrued = vault.incentive.reward_rate * (elapsed as u256);

            if (vault.total_shares > 0) {
                let deposit_rewards = (total_rewards_accrued * vault.incentive.deposit_weight) / RATE_SCALE_1E8;
                let reward_per_share = (deposit_rewards * SCALE_1E18) / vault.total_shares;
                vault.incentive.deposit_index = vault.incentive.deposit_index + (reward_per_share as u128);
            };
            if (vault.total_borrowed > 0) {
                let borrow_rewards = (total_rewards_accrued * vault.incentive.borrow_weight) / RATE_SCALE_1E8;
                let reward_per_borrow = (borrow_rewards * SCALE_1E18) / vault.total_borrowed;
                vault.incentive.borrow_index = vault.incentive.borrow_index + (reward_per_borrow as u128);
            };
        };

        vault.incentive.last_update_time = last_applicable_time;
    }

    public fun distribute_rewards(
        shared: String,
        user: vector<u8>,
        token: String,
        chain: String,
        provider: String,
        user_shares: u256,
        user_borrowed: u256,
        user_last_deposit_index: u128,
        user_last_borrow_index: u128,
        _cap: Permission
    ): (u128, u128) acquires GlobalVault, Permissions {
        let vault = find_vault(borrow_global_mut<GlobalVault>(@dev), token, chain, provider);
        if (vault.incentive.period_finish == 0) {
            return (user_last_deposit_index, user_last_borrow_index)
        };

        let total_rewards_to_mint = 0;

        if (user_shares > 0 && vault.incentive.deposit_index > user_last_deposit_index) {
            let index_diff = vault.incentive.deposit_index - user_last_deposit_index;
            let lender_reward = (user_shares * (index_diff as u256)) / SCALE_1E18;
            total_rewards_to_mint = total_rewards_to_mint + lender_reward;
        };

        if (user_borrowed > 0 && vault.incentive.borrow_index > user_last_borrow_index) {
            let index_diff = vault.incentive.borrow_index - user_last_borrow_index;
            let borrower_reward = (user_borrowed * (index_diff as u256)) / SCALE_1E18;
            total_rewards_to_mint = total_rewards_to_mint + borrower_reward;
        };

        if (total_rewards_to_mint > 0) {
            Margin::add_credit(shared, user, total_rewards_to_mint, Margin::give_permission(&borrow_global<Permissions>(@dev).margin));
        };

        (vault.incentive.deposit_index, vault.incentive.borrow_index)
    }

    public fun update(token: String, chain: String, provider: String, _cap: Permission) acquires GlobalVault {
        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);

        let current_time = timestamp::now_seconds();
        vault.last_update = current_time;

        if (vault.incentive.period_finish > 0) {
            let claim_grace_period_seconds = 2592000;
            if (current_time >= vault.incentive.period_finish + claim_grace_period_seconds) {
                vault.incentive = Incentive {
                    deployer: @0x0,
                    total_amount: 0,
                    reward_rate: 0,
                    deposit_weight: 0,
                    borrow_weight: 0,
                    period_finish: 0,
                    last_update_time: 0,
                    deposit_index: 0,
                    borrow_index: 0,
                };
            };
        };
    }

    fun internal_daily_withdraw_limit(token: String, provider_vault: &mut Vault, amount: u256) {
        let now_day = (timestamp::now_seconds() / 86400) as u16;
        if (provider_vault.w_tracker.day != now_day) {
            provider_vault.w_tracker.day = now_day;
            provider_vault.w_tracker.amount = 0;
            let metadata = TokensMetadata::get_coin_metadata_by_symbol(token);
            let tier_limit = (TokensTiers::market_daily_withdraw_limit(TokensMetadata::get_coin_metadata_tier(&metadata)) as u256);
            if (tier_limit > 0) {
                provider_vault.w_tracker.limit = (provider_vault.total_deposited * RATE_SCALE_1E8) / tier_limit;
            };
        };
        provider_vault.w_tracker.amount = provider_vault.w_tracker.amount + amount;
    }

    fun sync_perp_index(token: String, vault: &mut Vault): u256 {
        let now = timestamp::now_seconds();
        let dt = if (now > vault.perp_index_last_update) {
            ((now - vault.perp_index_last_update) as u256)
        } else {
            0
        };
        if (dt > 0) {
            let data = get_vault_data(token, vault);
            let delta = (SCALE_1E18 * data.final_borrow_rate * dt) / (RATE_SCALE_1E8 * 31_536_000);
            vault.perp_borrow_index = vault.perp_borrow_index + (delta as u128);
            vault.perp_index_last_update = now;
        };
        (vault.perp_borrow_index as u256)
    }

    public fun accrue_perp_borrow_index(token: String, chain: String, provider: String): u256 acquires GlobalVault {
        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, copy token, chain, provider);
        sync_perp_index(token, vault)
    }

// =========================================================================
// PERP PnL SETTLEMENT (Share-Ratio Dilution & Appreciation, No Raw Withdrawals)
// =========================================================================

    /// Settles a winning trader's net profit without withdrawing tokens from vault.storage.
    /// Mints LP shares at post-dilution NAV into the trader's shared LP store and updates
    /// Margin deposit so Margin & LP shares remain 1:1. Any profit fee stays in the vault.
    public fun record_perp_profit(
        shared: String,
        token: String,
        chain: String,
        provider: String,
        net_profit_scaled: u256,
        _cap: Permission
    ): u256 acquires GlobalVault, GlobalLPCapabilities, Permissions {
        if (net_profit_scaled == 0) { return 0 };

        let vaults = borrow_global_mut<GlobalVault>(@dev);
        let vault = find_vault(vaults, token, chain, provider);
        let total_assets = get_total_assets(vault);
        let total_shares = vault.total_shares;

        if (total_assets == 0 || total_shares == 0) { return 0 };

        let actual_profit = if (net_profit_scaled >= total_assets) {
            if (total_assets > SCALE_1E18) { total_assets - SCALE_1E18 } else { 0 }
        } else {
            net_profit_scaled
        };
        if (actual_profit == 0) { return 0 };

        let post_lp_assets = total_assets - actual_profit;
        let shares_to_mint_scaled = (actual_profit * total_shares) / post_lp_assets;
        let shares_to_mint_u64 = ((shares_to_mint_scaled / SCALE_1E18) as u64);
        if (shares_to_mint_u64 == 0) { return 0 };

        let minted_scaled = (shares_to_mint_u64 as u256) * SCALE_1E18;
        let actual_settled = (minted_scaled * total_assets) / (total_shares + minted_scaled);

        let vault_address = get_vault_address(&token, &chain, &provider);
        let lp_caps = borrow_global<GlobalLPCapabilities>(@dev);
        let cap = table::borrow(&lp_caps.caps, vault_address);

        let perms = borrow_global<Permissions>(@dev);
        let shared_perm = Shared::give_permission(&perms.shared_access);
        let shared_lp_store = Shared::ensure_shared_fungible_storage(shared, cap.lp_metadata, shared_perm);

        let shares_fa = fungible_asset::mint(&cap.mint_ref, shares_to_mint_u64);
        fungible_asset::deposit(shared_lp_store, shares_fa);

        vault.total_shares = total_shares + minted_scaled;
        vault.total_deposited = vault.total_deposited + actual_settled;
        vault.total_trader_profit_paid = vault.total_trader_profit_paid + actual_settled;

        Margin::p_add_deposit(
            shared, token, chain, provider, actual_settled,
            Margin::give_permission(&perms.margin)
        );

        actual_settled
    }

    /// Burns up to `loss_scaled` worth of the user's LP shares in `(token, chain, provider)`.
    /// Keeps vault.storage backed 1:1 while raising LP share price. Returns actual absorbed
    /// amount (1e18-scaled 9-dec units); any shortfall is handled as `perp_debt` by Perps.
    public fun absorb_perp_loss(
        shared: String,
        token: String,
        chain: String,
        provider: String,
        loss_scaled: u256,
        _cap: Permission
    ): u256 acquires GlobalVault, GlobalLPCapabilities, Permissions {
        if (loss_scaled == 0) { return 0 };

        let vaults = borrow_global_mut<GlobalVault>(@dev);
        if (!table::contains(&vaults.balances, token)) { return 0 };
        let token_table = table::borrow_mut(&mut vaults.balances, token);
        if (!map::contains_key(token_table, &chain)) { return 0 };
        let chain_map = map::borrow_mut(token_table, &chain);
        if (!map::contains_key(chain_map, &provider)) { return 0 };
        let vault = map::borrow_mut(chain_map, &provider);

        let total_assets = get_total_assets(vault);
        let total_shares = vault.total_shares;
        if (total_assets == 0 || total_shares == 0) { return 0 };

        let vault_address = get_vault_address(&token, &chain, &provider);
        let lp_caps = borrow_global<GlobalLPCapabilities>(@dev);
        if (!table::contains(&lp_caps.caps, vault_address)) { return 0 };
        let cap = table::borrow(&lp_caps.caps, vault_address);

        let perms = borrow_global<Permissions>(@dev);
        let shared_perm = Shared::give_permission(&perms.shared_access);
        let derived_address = Shared::return_shared_derived_address(shared);
        let shared_lp_store = Shared::ensure_shared_fungible_storage(shared, cap.lp_metadata, shared_perm);

        let primary_balance = primary_fungible_store::balance(derived_address, cap.lp_metadata);
        let custom_balance = fungible_asset::balance(shared_lp_store);
        let user_lp_balance = primary_balance + custom_balance;
        if (user_lp_balance == 0) { return 0 };

        let shares_to_burn_scaled = (loss_scaled * total_shares) / total_assets;
        let shares_to_burn_u64 = ((shares_to_burn_scaled / SCALE_1E18) as u64);
        if (shares_to_burn_u64 == 0 && loss_scaled > 0) {
            shares_to_burn_u64 = 1;
        };
        if (shares_to_burn_u64 > user_lp_balance) {
            shares_to_burn_u64 = user_lp_balance;
        };
        if (shares_to_burn_u64 == 0) { return 0 };

        let burned_scaled = (shares_to_burn_u64 as u256) * SCALE_1E18;
        if (burned_scaled > total_shares) {
            burned_scaled = total_shares;
        };

        let actual_loss_scaled = (burned_scaled * total_assets) / total_shares;
        let shares_fa = withdraw_lp_from_shared(shared, cap, shared_perm, shares_to_burn_u64);
        fungible_asset::burn(&cap.burn_ref, shares_fa);

        vault.total_shares = total_shares - burned_scaled;
        if (actual_loss_scaled >= vault.total_deposited) {
            vault.total_deposited = 0;
        } else {
            vault.total_deposited = vault.total_deposited - actual_loss_scaled;
        };
        vault.total_trader_loss_captured = vault.total_trader_loss_captured + actual_loss_scaled;

        Margin::p_remove_deposit(
            shared, token, chain, provider, actual_loss_scaled,
            Margin::give_permission(&perms.margin)
        );

        actual_loss_scaled
    }

// === PUBLIC VIEWS === //
   
    #[view]
    public fun get_perp_borrow_index(token: String, chain: String, provider: String): u256 acquires GlobalVault {
        let vault = find_vault_ro(borrow_global<GlobalVault>(@dev), &token, &chain, &provider);
        let now = timestamp::now_seconds();
        let dt = if (now > vault.perp_index_last_update) {
            ((now - vault.perp_index_last_update) as u256)
        } else {
            0
        };
        let idx = (vault.perp_borrow_index as u256);
        if (dt == 0) { return idx };
        let data = get_vault_data(token, vault);
        idx + (SCALE_1E18 * data.final_borrow_rate * dt) / (RATE_SCALE_1E8 * 31_536_000)
    }
   
    #[view]
    public fun return_raw_data_vault(token: String, chain: String, provider: String): (u256, u256, u256, u256) acquires GlobalVault {
        let vault = find_vault_ro(borrow_global<GlobalVault>(@dev), &token, &chain, &provider);
        let data = get_vault_data(token, vault);
        (data.utilization, data.qiara_native_apr, data.final_lend_rate, data.final_borrow_rate)
    }

    #[view]
    public fun return_raw_vault(token: String, chain: String, provider: String): (
        u256, u256, u256, u256, u256, u256, u256, u256, u256, u256, u64,
        u256, u256, u256
    ) acquires GlobalVault {
        let vault = find_vault_ro(borrow_global<GlobalVault>(@dev), &token, &chain, &provider);
        let total_supply = vault.total_deposited + vault.virtual_deposited;
        let total_debt = vault.total_borrowed + vault.virtual_borrowed;
        let liquidity = if (total_supply > total_debt) { total_supply - total_debt } else { 0 };

        (
            liquidity,                                  // 1
            vault.total_borrowed,                       // 2
            vault.total_deposited,                      // 3
            vault.total_staked,                         // 4
            vault.total_native_accumulated_rewards,     // 5
            vault.total_accumulated_interest,           // 6
            vault.virtual_borrowed,                     // 7
            vault.virtual_deposited,                    // 8
            vault.total_shares,                         // 9
            vault.total_staked_locked_fee,              // 10
            vault.last_update,                          // 11 (u64)
            vault.total_perp_leverage_borrowed,         // 12
            vault.total_trader_profit_paid,             // 13
            vault.total_trader_loss_captured            // 14
        )
    }

    #[view]
    public fun return_raw_vault_incentive(token: String, chain: String, provider: String): (u64, u64, u256) acquires GlobalVault {
        let vault = find_vault_ro(borrow_global<GlobalVault>(@dev), &token, &chain, &provider);
        (vault.incentive.period_finish, vault.incentive.last_update_time, vault.incentive.reward_rate)
    }

    #[view]
    public fun return_perp_leverage_borrowed(token: String, chain: String, provider: String): u256 acquires GlobalVault {
        let vault = find_vault_ro(borrow_global<GlobalVault>(@dev), &token, &chain, &provider);
        vault.total_perp_leverage_borrowed
    }

    #[view]
    public fun return_storage(token: String, chain: String, provider: String): Object<FungibleStore> acquires GlobalVault {
        let vault = find_vault_ro(borrow_global<GlobalVault>(@dev), &token, &chain, &provider);
        vault.storage
    }

    #[view]
    public fun return_lp_metadata(token: String, chain: String, provider: String): Object<Metadata> acquires GlobalLPCapabilities {
        let vault_address = get_vault_address(&token, &chain, &provider);
        let lp_caps = borrow_global<GlobalLPCapabilities>(@dev);
        let cap = table::borrow(&lp_caps.caps, vault_address);
        cap.lp_metadata
    }

    #[view]
    public fun return_all_vault_keys(tokens: vector<String>): (vector<String>, vector<String>, vector<String>) acquires GlobalVault {
        let vaults = borrow_global<GlobalVault>(@dev);
        let all_tokens = vector::empty<String>();
        let all_chains = vector::empty<String>();
        let all_providers = vector::empty<String>();

        let len = vector::length(&tokens);
        let token_idx = 0;

        while (token_idx < len) {
            let token = *vector::borrow(&tokens, token_idx);
            if (table::contains(&vaults.balances, token)) {
                let token_table = table::borrow(&vaults.balances, token);
                let chains = map::keys(token_table);
                let num_chains = vector::length(&chains);
                let chain_idx = 0;

                while (chain_idx < num_chains) {
                    let chain = *vector::borrow(&chains, chain_idx);
                    let providers_map = map::borrow(token_table, &chain);
                    let providers = map::keys(providers_map);
                    let num_providers = vector::length(&providers);
                    let p_idx = 0;
                    while (p_idx < num_providers) {
                        vector::push_back(&mut all_tokens, token);
                        vector::push_back(&mut all_chains, chain);
                        vector::push_back(&mut all_providers, *vector::borrow(&providers, p_idx));
                        p_idx = p_idx + 1;
                    };
                    chain_idx = chain_idx + 1;
                };
            };
            token_idx = token_idx + 1;
        };

        (all_tokens, all_chains, all_providers)
    }

    #[view]
    public fun return_vaults(tokens: vector<String>): Map<String, Map<String, Map<String, FullVault>>> acquires GlobalVault {
        let vaults = borrow_global<GlobalVault>(@dev);
        let out = map::new<String, Map<String, Map<String, FullVault>>>();
        let len = vector::length(&tokens);

        while (len > 0) {
            let token = *vector::borrow(&tokens, len - 1);
            if (table::contains(&vaults.balances, token)) {
                let token_table = table::borrow(&vaults.balances, token);
                let new_chain_map = map::new<String, Map<String, FullVault>>();
                let chains = map::keys(token_table);
                let num_chains = vector::length(&chains);
                let chain_idx = 0;

                while (chain_idx < num_chains) {
                    let chain = *vector::borrow(&chains, chain_idx);
                    let providers_map = map::borrow(token_table, &chain);
                    let new_provider_map = map::new<String, FullVault>();
                    let providers = map::keys(providers_map);
                    let num_providers = vector::length(&providers);
                    let provider_idx = 0;

                    while (provider_idx < num_providers) {
                        let provider = *vector::borrow(&providers, provider_idx);
                        let vault = map::borrow(providers_map, &provider);
                        let data = get_vault_data(token, vault);
                        map::add(&mut new_provider_map, provider, FullVault { vault: *vault, data });
                        provider_idx = provider_idx + 1;
                    };

                    map::add(&mut new_chain_map, chain, new_provider_map);
                    chain_idx = chain_idx + 1;
                };

                map::upsert(&mut out, token, new_chain_map);
            };
            len = len - 1;
        };
        out
    }

    #[view]
    public fun preview_withdraw_math(
        shared: String,
        token: String,
        chain: String,
        provider: String,
        amount: u64
    ): (u64, u64, bool, u64, u64, bool) acquires GlobalVault, GlobalLPCapabilities, Permissions {
        let vaults = borrow_global<GlobalVault>(@dev);
        let vault = find_vault_ro(vaults, &token, &chain, &provider);

        let raw_scaled = (amount as u256) * SCALE_1E18;
        let total_assets = get_total_assets(vault);
        let total_shares = vault.total_shares;

        let shares_to_burn_scaled = if (total_assets == 0 || total_shares == 0) {
            raw_scaled
        } else {
            (raw_scaled * total_shares) / total_assets
        };
        let shares_to_burn_u64 = ((shares_to_burn_scaled / SCALE_1E18) as u64);

        let user_lp_balance = get_shared_lp_balance(shared, token, chain, provider);
        let has_enough_shares = user_lp_balance >= shares_to_burn_u64;

        let vault_underlying_balance = fungible_asset::balance(vault.storage);
        let has_enough_liquidity = vault_underlying_balance >= amount;

        (
            shares_to_burn_u64,
            user_lp_balance,
            has_enough_shares,
            amount,
            vault_underlying_balance,
            has_enough_liquidity
        )
    }

    #[view]
    public fun get_shared_lp_balance(shared: String, token: String, chain: String, provider: String): u64 acquires GlobalLPCapabilities, Permissions {
        let vault_address = get_vault_address(&token, &chain, &provider);
        if (!exists<GlobalLPCapabilities>(@dev)) {
            return 0
        };

        let lp_caps = borrow_global<GlobalLPCapabilities>(@dev);
        if (!table::contains(&lp_caps.caps, vault_address)) {
            return 0
        };
        let cap = table::borrow(&lp_caps.caps, vault_address);

        let derived_address = Shared::return_shared_derived_address(shared);
        if (derived_address == @0x0) {
            return 0
        };

        let primary = primary_fungible_store::balance(derived_address, cap.lp_metadata);
        let shared_perm = Shared::give_permission(&borrow_global<Permissions>(@dev).shared_access);
        let custom_store = Shared::ensure_shared_fungible_storage(shared, cap.lp_metadata, shared_perm);
        let custom = fungible_asset::balance(custom_store);
        primary + custom
    }

    #[view]
    public fun get_shared_underlying_balance(shared: String, token: String): u64 {
        let derived_address = Shared::return_shared_derived_address(shared);
        if (derived_address == @0x0) {
            return 0
        };
        primary_fungible_store::balance(derived_address, TokensCore::get_metadata(token))
    }

    #[view]
    public fun get_all_shared_balances(shared: String, token: String, chain: String, provider: String): (u64, u64) acquires GlobalLPCapabilities, Permissions {
        let lp_balance = get_shared_lp_balance(shared, token, chain, provider);
        let underlying_balance = get_shared_underlying_balance(shared, token);
        (lp_balance, underlying_balance)
    }

    #[view]
    public fun get_utilization_ratio(deposited: u256, virtual_deposited: u256, borrowed: u256, virtual_borrowed: u256, staked: u256): u256 {
        let positive_supply = deposited + staked + virtual_deposited;
        let negative_supply = borrowed + virtual_borrowed;
        if (positive_supply == 0 || negative_supply == 0) {
            0
        } else {
            (negative_supply * RATE_SCALE_1E8) / positive_supply
        }
    }

    #[view]
    public fun return_perp_pnl_stats(token: String, chain: String, provider: String): (u256, u256) acquires GlobalVault {
        let vault = find_vault_ro(borrow_global<GlobalVault>(@dev), &token, &chain, &provider);
        (vault.total_trader_profit_paid, vault.total_trader_loss_captured)
    }

    struct UserRewardDetail has copy, drop, store {
        token: String,
        chain: String,
        provider: String,
        lp_share_yield: u256,
        pending_incentive_credits: u256,
        stored_user_rewards: u256,
        lp_share_yield_usd: u256,
    }

    fun compute_user_rewards_for_vault(
        vault: &Vault,
        shared: String,
        token: String,
        chain: String,
        provider: String
    ): (u256, u256, u256) acquires GlobalLPCapabilities, Permissions {
        let (
            user_deposited, user_borrowed, _, _, _,
            stored_user_rewards, _, _,
            user_incentive_deposit_index, user_incentive_borrow_index,
            _, _, _
        ) = Margin::get_user_raw_balance(shared, token, chain, provider);

        let user_lp_u64 = get_shared_lp_balance(shared, token, chain, provider);
        let user_shares_scaled = (user_lp_u64 as u256) * SCALE_1E18;
        let total_assets = get_total_assets(vault);
        let redeemable_assets = if (vault.total_shares > 0) {
            (user_shares_scaled * total_assets) / vault.total_shares
        } else {
            0
        };
        let lp_share_yield = if (redeemable_assets > user_deposited) {
            redeemable_assets - user_deposited
        } else {
            0
        };

        let pending_incentive_credits: u256 = 0;
        if (vault.incentive.period_finish != 0) {
            let current_time = timestamp::now_seconds();
            let last_applicable = if (current_time < vault.incentive.period_finish) {
                current_time
            } else {
                vault.incentive.period_finish
            };
            let dep_idx = vault.incentive.deposit_index;
            let bor_idx = vault.incentive.borrow_index;

            if (last_applicable > vault.incentive.last_update_time) {
                let elapsed = last_applicable - vault.incentive.last_update_time;
                let total_accrued = vault.incentive.reward_rate * (elapsed as u256);
                if (vault.total_shares > 0) {
                    let dep_rew = (total_accrued * vault.incentive.deposit_weight) / RATE_SCALE_1E8;
                    dep_idx = dep_idx + ((dep_rew * SCALE_1E18 / vault.total_shares) as u128);
                };
                if (vault.total_borrowed > 0) {
                    let bor_rew = (total_accrued * vault.incentive.borrow_weight) / RATE_SCALE_1E8;
                    bor_idx = bor_idx + ((bor_rew * SCALE_1E18 / vault.total_borrowed) as u128);
                };
            };

            if (user_shares_scaled > 0 && dep_idx > (user_incentive_deposit_index as u128)) {
                let diff = dep_idx - (user_incentive_deposit_index as u128);
                pending_incentive_credits = pending_incentive_credits + ((user_shares_scaled * (diff as u256)) / SCALE_1E18);
            };
            if (user_borrowed > 0 && bor_idx > (user_incentive_borrow_index as u128)) {
                let diff = bor_idx - (user_incentive_borrow_index as u128);
                pending_incentive_credits = pending_incentive_credits + ((user_borrowed * (diff as u256)) / SCALE_1E18);
            };
        };

        (lp_share_yield, pending_incentive_credits, stored_user_rewards)
    }

    #[view]
    public fun get_user_all_rewards(shared: String): (u256, u256, u256, u256, vector<UserRewardDetail>) acquires GlobalVault, GlobalLPCapabilities, Permissions {
        let vaults = borrow_global<GlobalVault>(@dev);
        let (tokens, chains, providers) = Margin::return_user_position_keys(shared);

        let total_lp_yield_usd: u256 = 0;
        let total_pending_incentive_usd: u256 = 0;
        let total_stored_rewards_usd: u256 = 0;
        let details = vector::empty<UserRewardDetail>();

        let len = vector::length(&tokens);
        let i = 0;
        while (i < len) {
            let token = *vector::borrow(&tokens, i);
            let chain = *vector::borrow(&chains, i);
            let provider = *vector::borrow(&providers, i);

            if (table::contains(&vaults.balances, token)) {
                let token_table = table::borrow(&vaults.balances, token);
                if (map::contains_key(token_table, &chain)) {
                    let chain_map = map::borrow(token_table, &chain);
                    if (map::contains_key(chain_map, &provider)) {
                        let vault = map::borrow(chain_map, &provider);
                        let (lp_share_yield, pending_incentive_credits, stored_user_rewards) =
                            compute_user_rewards_for_vault(vault, shared, token, chain, provider);

                        let metadata = TokensMetadata::get_coin_metadata_by_symbol(token);
                        let price = (TokensMetadata::get_coin_metadata_price(&metadata) as u256);
                        let denom = (TokensMetadata::get_coin_metadata_denom(&metadata) as u256);

                        let lp_yield_usd = if (denom > 0) { (lp_share_yield * price) / denom } else { 0 };
                        let stored_usd = if (denom > 0) { (stored_user_rewards * price) / denom } else { 0 };

                        total_lp_yield_usd = total_lp_yield_usd + lp_yield_usd;
                        total_pending_incentive_usd = total_pending_incentive_usd + pending_incentive_credits;
                        total_stored_rewards_usd = total_stored_rewards_usd + stored_usd;

                        if (lp_share_yield > 0 || pending_incentive_credits > 0 || stored_user_rewards > 0) {
                            vector::push_back(&mut details, UserRewardDetail {
                                token,
                                chain,
                                provider,
                                lp_share_yield,
                                pending_incentive_credits,
                                stored_user_rewards,
                                lp_share_yield_usd: lp_yield_usd,
                            });
                        };
                    };
                };
            };
            i = i + 1;
        };

        let total_combined_usd = total_lp_yield_usd + total_pending_incentive_usd + total_stored_rewards_usd;
        (total_lp_yield_usd, total_pending_incentive_usd, total_stored_rewards_usd, total_combined_usd, details)
    }

    #[view]
    public fun calculate_minimal_apr(id: u8, utilization: u256): (u256, u256, u256) {
        let raw_utilization = utilization;
        let u = utilization / 10000;
        let utilx4 = u * u * u * u;
        let qiara_base_apr = (TokensTiers::market_base_lending_apr(id) as u256);

        let slashing = 1_000_000_000;
        if (id == 254) {
            slashing = slashing - RATE_SCALE_1E8;
        } else if (id != 255) {
            slashing = slashing - RATE_SCALE_1E8 - ((id as u256) * RATE_SCALE_1E8);
        };

        let x = (qiara_base_apr * utilx4) / 1_000_000;
        let base_curve = (x / slashing) + qiara_base_apr;
        let borrow_apr = (base_curve * (u / 50)) / 100 + base_curve;

        let lender_share_bps: u256 = 75;
        let final_apr = (borrow_apr * raw_utilization * lender_share_bps) / (RATE_SCALE_1E8 * 100);

        (qiara_base_apr, final_apr, borrow_apr)
    }

// === INTERNAL HELPERS === //
    fun find_vault(vaults: &mut GlobalVault, token: String, chain: String, provider: String): &mut Vault {
        assert!(table::contains(&vaults.balances, token), ERROR_VAULT_DOES_NOT_EXIST);
        let token_table = table::borrow_mut(&mut vaults.balances, token);
        assert!(map::contains_key(token_table, &chain), ERROR_VAULT_DOES_NOT_EXIST);
        let chain_map = map::borrow_mut(token_table, &chain);
        assert!(map::contains_key(chain_map, &provider), ERROR_VAULT_DOES_NOT_EXIST);
        map::borrow_mut(chain_map, &provider)
    }

    fun find_vault_ro(vaults: &GlobalVault, token: &String, chain: &String, provider: &String): &Vault {
        assert!(table::contains(&vaults.balances, *token), ERROR_VAULT_DOES_NOT_EXIST);
        let token_table = table::borrow(&vaults.balances, *token);
        assert!(map::contains_key(token_table, chain), ERROR_VAULT_DOES_NOT_EXIST);
        let chain_map = map::borrow(token_table, chain);
        assert!(map::contains_key(chain_map, provider), ERROR_VAULT_DOES_NOT_EXIST);
        map::borrow(chain_map, provider)
    }

    fun create_vault_internal(
        admin: &signer,
        vaults: &mut GlobalVault,
        token: String,
        chain: String,
        provider: String
    ) acquires GlobalLPCapabilities {
        ChainTypes::ensure_valid_chain_name(chain);

        let synthetic_metadata = TokensCore::get_metadata(token);
        let raw_metadata = if (chain == utf8(b"Aptos")) {
            let addr_str = TokensType::get_token_address_from_name(chain, token);
            let token_addr = string_to_address(&addr_str);
            if (object::object_exists<Metadata>(token_addr)) {
                object::address_to_object<Metadata>(token_addr)
            } else {
                synthetic_metadata
            }
        } else {
            synthetic_metadata
        };

        if (!table::contains(&vaults.balances, token)) {
            table::add(&mut vaults.balances, token, map::new<String, Map<String, Vault>>());
        };
        let token_table = table::borrow_mut(&mut vaults.balances, token);
        if (!map::contains_key(token_table, &chain)) {
            map::add(token_table, chain, map::new<String, Vault>());
        };

        let chain_map = map::borrow_mut(token_table, &chain);
        if (!map::contains_key(chain_map, &provider)) {
            let lp_seed = *String::bytes(&token);
            vector::append(&mut lp_seed, *String::bytes(&chain));
            vector::append(&mut lp_seed, *String::bytes(&provider));
            vector::append(&mut lp_seed, b"-V125-LP");

            let lp_constructor_ref = object::create_named_object(admin, lp_seed);
            let lp_object_signer = object::generate_signer(&lp_constructor_ref);

            let name_bytes = b"Qiara LP ";
            vector::append(&mut name_bytes, *String::bytes(&token));
            let lp_name = utf8(name_bytes);

            let symbol_bytes = b"LP_";
            vector::append(&mut symbol_bytes, *String::bytes(&token));
            let lp_symbol = utf8(symbol_bytes);

            let decimals = fungible_asset::decimals(raw_metadata);

            primary_fungible_store::create_primary_store_enabled_fungible_asset(
                &lp_constructor_ref,
                std::option::none(),
                lp_name,
                lp_symbol,
                decimals,
                utf8(b""),
                utf8(b"")
            );

            let mint_ref = fungible_asset::generate_mint_ref(&lp_constructor_ref);
            let burn_ref = fungible_asset::generate_burn_ref(&lp_constructor_ref);
            let lp_metadata = object::object_from_constructor_ref<Metadata>(&lp_constructor_ref);
            let vault_extend_ref = object::generate_extend_ref(&lp_constructor_ref);

            let store_constructor_ref = object::create_object_from_account(&lp_object_signer);
            let vault_store = fungible_asset::create_store(&store_constructor_ref, synthetic_metadata);

            let raw_constructor_ref = object::create_object_from_account(&lp_object_signer);
            let raw_vault_store = fungible_asset::create_store(&raw_constructor_ref, raw_metadata);

            let vault_address = get_vault_address(&token, &chain, &provider);
            let lp_caps = borrow_global_mut<GlobalLPCapabilities>(@dev);
            table::add(&mut lp_caps.caps, vault_address, LPCapabilities {
                mint_ref,
                burn_ref,
                lp_metadata,
                vault_extend_ref,
            });

            map::add(chain_map, provider, Vault {
                last_update: timestamp::now_seconds(),
                total_shares: 0,
                total_staked: 0,
                total_native_accumulated_rewards: 0,
                total_accumulated_interest: 0,
                virtual_deposited: 0,
                virtual_borrowed: 0,
                total_perp_leverage_borrowed: 0,
                total_borrowed: 0,
                total_deposited: 0,
                total_staked_locked_fee: 0,
                total_trader_profit_paid: 0,
                total_trader_loss_captured: 0,
                w_tracker: WithdrawTracker { day: ((timestamp::now_seconds() / 86400) as u16), amount: 0, limit: 0 },
                storage: vault_store,
                raw_storage: raw_vault_store,
                perp_borrow_index: (SCALE_1E18 as u128),
                perp_index_last_update: timestamp::now_seconds(),
                incentive: Incentive {
                    deployer: @0x0,
                    total_amount: 0,
                    reward_rate: 0,
                    deposit_weight: 0,
                    borrow_weight: 0,
                    period_finish: 0,
                    last_update_time: 0,
                    deposit_index: 0,
                    borrow_index: 0,
                }
            });
        };
    }

    fun get_vault_data(token: String, vault: &Vault): Data {
        let metadata = TokensMetadata::get_coin_metadata_by_symbol(token);
        let id = (TokensMetadata::get_coin_metadata_tier(&metadata) as u8);

        let utilization = get_utilization_ratio(
            vault.total_deposited,
            vault.virtual_deposited,
            vault.total_borrowed,
            vault.virtual_borrowed,
            0
        );

        let (qiara_base_apr, final_lend_rate, final_borrow_rate) = calculate_minimal_apr(id, utilization);
        Data {
            utilization,
            qiara_native_apr: qiara_base_apr,
            final_lend_rate,
            final_borrow_rate,
        }
    }

    fun get_total_assets(vault: &Vault): u256 {
        let positive = vault.total_deposited
            + vault.total_accumulated_interest
            + vault.total_native_accumulated_rewards
            + vault.total_staked_locked_fee
            + vault.total_staked
            + vault.total_trader_loss_captured;

        if (positive > vault.total_trader_profit_paid) {
            positive - vault.total_trader_profit_paid
        } else {
            0
        }
    }

    fun string_to_address(s: &String): address {
        let bytes = String::bytes(s);
        let len = vector::length(bytes);
        let start = 0;

        if (len > 2 && *vector::borrow(bytes, 0) == 48 && (*vector::borrow(bytes, 1) == 120 || *vector::borrow(bytes, 1) == 88)) {
            start = 2;
        };

        let hex_bytes = vector::empty<u8>();
        let i = start;
        while (i < len) {
            vector::push_back(&mut hex_bytes, *vector::borrow(bytes, i));
            i = i + 1;
        };

        if (vector::length(&hex_bytes) % 2 != 0) {
            vector::insert(&mut hex_bytes, 0, 48);
        };
        while (vector::length(&hex_bytes) < 64) {
            vector::insert(&mut hex_bytes, 0, 48);
        };

        let addr_bytes = vector::empty<u8>();
        let k = 0;
        let hex_len = vector::length(&hex_bytes);
        while (k < hex_len) {
            let high = hex_char_to_val(*vector::borrow(&hex_bytes, k));
            let low = hex_char_to_val(*vector::borrow(&hex_bytes, k + 1));
            vector::push_back(&mut addr_bytes, (high << 4) | low);
            k = k + 2;
        };

        from_bcs::to_address(addr_bytes)
    }

    fun hex_char_to_val(c: u8): u8 {
        if (c >= 48 && c <= 57) { c - 48 }
        else if (c >= 97 && c <= 102) { c - 97 + 10 }
        else if (c >= 65 && c <= 70) { c - 65 + 10 }
        else { 0 }
    }
}