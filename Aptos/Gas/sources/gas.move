module dev::QiaraGasV16 {
    use std::signer;
    use std::string::{Self as String, String, utf8};
    use std::vector;
    use std::table;
    use std::timestamp;
    use std::bcs;
    use aptos_std::simple_map::{Self as map, SimpleMap as Map};
    use aptos_std::math128::{Self as math128};

    use event::QiaraEventV1::{Self as Event};
    use dev::QiaraOracleV18::{Self as Oracle};
    use dev::QiaraStorageV26::{Self as storage};
// === ERRORS === //
    const ERROR_NOT_ADMIN: u64 = 1;
    const ERROR_MARKET_ALREADY_EXISTS: u64 = 2;
    const ERROR_LEVERAGE_TOO_LOW: u64 = 3;
    const ERROR_SENDER_DOESNT_MATCH_SIGNER: u64 = 4;
    const ERROR_UNKNOWN_PERP_TYPE: u64 = 5;
    const ERROR_RESERVE_RATIO_TOO_LOW: u64 = 6;

// === ACCESS === //
    struct Access has store, key, drop {}
    struct Permission has key, drop {}

    public fun give_access(s: &signer): Access {
        assert!(signer::address_of(s) == @dev, ERROR_NOT_ADMIN);
        Access {}
    }

    public fun give_permission(access: &Access): Permission {
        Permission {}
    }

/// === STRUCTS ===

    struct Gas has copy, key, store {
        avg_leverage: u64,
        usd_perps_volume: u256,
        usd_deposits: u256,
        usd_withdrawals: u256,
        usd_borrows: u256,
        reserve_ratio: u256,
        reserve_history: vector<ReserveChange>,   // <-- new
        gas: u256,               // Instantaneous fee rate
        global_gas_index: u256,  // Cumulative global interest index
        last_update: u64,
    }

struct ReserveChange has copy, drop, store {
    ratio: u256,           // proposed ratio, e6 scale
    user_usd_value: u256,  // weight (Oracle-converted notional)
}

/// === INIT ===
    fun init_module(admin: &signer) {
        if (!exists<Gas>(@dev)) {
move_to(admin, Gas {
    usd_perps_volume: 0,
    avg_leverage: 0,
    usd_deposits: 0,
    usd_withdrawals: 0,
    usd_borrows: 0,
    reserve_ratio: 0,            
    reserve_history: vector::empty(),   // <-- new
    gas: 0,
    global_gas_index: 0,
    last_update: timestamp::now_seconds(),
});

        };
    }

    public fun add_leverage(_token: String, leverage: u64, volume: u256, _cap: Permission): u256 acquires Gas {
        let gas = borrow_global_mut<Gas>(@dev);
        
        if (volume == 0) {
            let (gas_rate, _, _, _, _, _) = calculateGas(gas, 0, 0);
            return gas_rate
        };

        let old_volume = gas.usd_perps_volume;
        let new_volume = old_volume + volume;

        let old_weighted_leverage = (gas.avg_leverage as u256) * old_volume;
        let new_weighted_leverage = (leverage as u256) * volume;
        let new_avg_leverage = (old_weighted_leverage + new_weighted_leverage) / new_volume;

        gas.avg_leverage = (new_avg_leverage as u64);
        gas.usd_perps_volume = new_volume;

        let (gas_rate, _, _, _, _, _) = calculateGas(gas, 0, 0);
        return gas_rate
    }

    public fun add_deposit(token: String, deposit: u256, _cap: Permission): u256 acquires Gas {
        let gas = borrow_global_mut<Gas>(@dev);
        let usd_val = Oracle::convert_to_usd(token, deposit);

        let (gas_rate, _, _, _, _, _) = calculateGas(gas, usd_val, 0);
        gas.usd_deposits = gas.usd_deposits + usd_val;

        return gas_rate
    }

public fun change_reserve_ratio(
    token: String,
    new_ratio: u256,
    user_amount: u256,
    _cap: Permission,
): u256 acquires Gas {
    let min_ratio = (get_minimum_perp_reserve_ratio() as u256);

    assert!(new_ratio >= min_ratio, ERROR_RESERVE_RATIO_TOO_LOW);

    let gas = borrow_global_mut<Gas>(@dev);
    let user_usd_value = Oracle::convert_to_usd(token, user_amount);


    // 1. Append the new proposal
    vector::push_back(&mut gas.reserve_history, ReserveChange {ratio: new_ratio,user_usd_value,});

    // 2. Trim FIFO so we keep at most get_max_reserve_history() entries
    while (vector::length(&gas.reserve_history) > get_max_reserve_history()) {
        vector::remove(&mut gas.reserve_history, 0);
    };

    // 3. Smoothed ratio = USD-weighted average across the window
    let len = vector::length(&gas.reserve_history);
    let weighted_sum = 0u256;
    let total_weight = 0u256;
    let i = 0;
    while (i < len) {
        let e = vector::borrow(&gas.reserve_history, i);
        weighted_sum = weighted_sum + e.ratio * e.user_usd_value;
        total_weight = total_weight + e.user_usd_value;
        i = i + 1;
    };

    let computed = if (total_weight == 0) {
        // every caller so far passed 0 notional -> fall back to plain average
        let sum = 0u256;
        let j = 0;
        while (j < len) {
            sum = sum + vector::borrow(&gas.reserve_history, j).ratio;
            j = j + 1;
        };
        sum / (len as u256)
    } else {
        weighted_sum / total_weight
    };

    // 4. Defensive floor: covers entries stored when the constant was lower
    //    (or if it's ever raised again later).
    gas.reserve_ratio = if (computed < min_ratio) { min_ratio } else { computed };
    gas.reserve_ratio
}

    public fun add_withdraw(token: String, withdraw: u256, _cap: Permission): u256 acquires Gas {
        let gas = borrow_global_mut<Gas>(@dev);
        let usd_val = Oracle::convert_to_usd(token, withdraw);

        let (gas_rate, _, _, _, _, _) = calculateGas(gas, 0, usd_val);
        gas.usd_withdrawals = gas.usd_withdrawals + usd_val;

        return gas_rate
    }

    public fun add_borrow(token: String, borrow: u256, _cap: Permission): u256 acquires Gas {
        let gas = borrow_global_mut<Gas>(@dev);
        let usd_val = Oracle::convert_to_usd(token, borrow);

        let (gas_rate, _, _, _, _, _) = calculateGas(gas, 0, usd_val);
        gas.usd_borrows = gas.usd_borrows + usd_val;

        return gas_rate
    }


    public entry fun dev_reset_gas(admin: &signer) acquires Gas {
        assert!(signer::address_of(admin) == @dev, ERROR_NOT_ADMIN);
        let gas = borrow_global_mut<Gas>(@dev);
        gas.usd_deposits = 0;
        gas.usd_withdrawals = 0;
        gas.usd_borrows = 0;
        gas.usd_perps_volume = 0;
        gas.reserve_ratio = 0;
        gas.reserve_history = vector::empty();
        gas.avg_leverage = 0;
        gas.gas = 0;
        gas.global_gas_index = 0; // Reset index back to 0
        gas.last_update = timestamp::now_seconds();
    }

    #[view]
    public fun calculateGas_test(deposits: u256,withdrawals: u256,new_deposit: u256,new_withdrawal: u256,leverage: u256,last_update_sec: u256): (u256, u256, u256, u256, u256, u256) {
        let base = 500_000;
        let withdrawal_weight = 1_000_000;
        let e6 = 1_000_000;
        
        let e8 = 100_000_000u256;
        let percentage_decay = 2_500u256; 
        let max_decay = 25_000_000u256;   

        let decay_pct = if (percentage_decay * last_update_sec > max_decay) {
            max_decay
        } else {
            percentage_decay * last_update_sec
        };

        let deposit_decay = (deposits * decay_pct) / e8;
        let previous_deposit_impact = if (deposit_decay >= deposits) {
            0
        } else {
            deposits - deposit_decay
        };

        let withdrawal_decay = (withdrawals * decay_pct) / e8;
        let previous_withdrawal_impact = if (withdrawal_decay >= withdrawals) {
            0
        } else {
            withdrawals - withdrawal_decay
        };

        let new_deposits = new_deposit + previous_deposit_impact;
        let new_withdrawals = new_withdrawal + previous_withdrawal_impact;

        let ratio = (new_withdrawals * withdrawal_weight) / (new_deposits + 1);

        let total_fee = (base * ((ratio * ratio) / e6) / e6) + leverage + base;

        // Calculate the actual fee the user pays over `last_update_sec` at rate `total_fee`
        let amount = new_deposit + new_withdrawal;
        let index_diff = total_fee * last_update_sec;
        let user_fee = (amount * index_diff) / e8 / 31_536_000;

        let data = vector[
            Event::create_data_struct(utf8(b"gas"), utf8(b"u256"), bcs::to_bytes(&total_fee)),
            Event::create_data_struct(utf8(b"previous_deposit_impact"), utf8(b"u256"), bcs::to_bytes(&previous_deposit_impact)),
            Event::create_data_struct(utf8(b"previous_withdrawal_impact"), utf8(b"u256"), bcs::to_bytes(&previous_withdrawal_impact)),
        ];

        Event::emit_historical_event(utf8(b"Gas"), data);
        
        return (
            total_fee, 
            previous_deposit_impact, 
            previous_withdrawal_impact, 
            new_deposits, 
            user_fee,                   // Actual fee the user pays (replaced new_withdrawals)
            ((ratio * ratio) / e6)
        )
    }

    public fun calculateGas(gas_ref: &mut Gas, deposit: u256, withdrawal: u256): (u256, u256, u256, u256, u256, u256) {
        let base = 500_000;
        let withdrawal_weight = 1_000_000;
        let e6 = 1_000_000;
        
        let e8 = 100_000_000u256;
        let percentage_decay = 2_500u256; 
        let max_decay = 25_000_000u256;   

        let now = timestamp::now_seconds();
        let last_update_sec = if (now > gas_ref.last_update) {
            ((now - gas_ref.last_update) as u256)
        } else {
            0
        };

        // 1. UPDATE THE CUMULATIVE GLOBAL INDEX FIRST
        gas_ref.global_gas_index = gas_ref.global_gas_index + (gas_ref.gas * last_update_sec);

        // 2. Standard decay logic with 100% scale division
        let decay_pct = if (percentage_decay * last_update_sec > max_decay) {
            max_decay
        } else {
            percentage_decay * last_update_sec
        };

        let deposit_decay = (gas_ref.usd_deposits * decay_pct) / e8;
        let previous_deposit_impact = if (deposit_decay >= gas_ref.usd_deposits) {
            0
        } else {
            gas_ref.usd_deposits - deposit_decay
        };

        let withdrawal_decay = (gas_ref.usd_withdrawals * decay_pct) / e8;
        let previous_withdrawal_impact = if (withdrawal_decay >= gas_ref.usd_withdrawals) {
            0
        } else {
            gas_ref.usd_withdrawals - withdrawal_decay
        };
        
        let new_deposits = deposit + previous_deposit_impact;
        let new_withdrawals = withdrawal + previous_withdrawal_impact;

        let ratio = (new_withdrawals * withdrawal_weight) / (new_deposits + 1);
        let total_fee = (base * ((ratio * ratio) / e6) / e6) + (gas_ref.avg_leverage as u256) + base;

        let data = vector[
            Event::create_data_struct(utf8(b"gas"), utf8(b"u256"), bcs::to_bytes(&total_fee)),
            Event::create_data_struct(utf8(b"previous_deposit_impact"), utf8(b"u256"), bcs::to_bytes(&previous_deposit_impact)),
            Event::create_data_struct(utf8(b"previous_withdrawal_impact"), utf8(b"u256"), bcs::to_bytes(&previous_withdrawal_impact)),
        ];

        Event::emit_historical_event(utf8(b"Gas"), data);
        
        // 3. Save the new fee rate and update the timestamp reference for the NEXT period
        gas_ref.gas = total_fee;
        gas_ref.last_update = now;

        return (
            total_fee,
            previous_deposit_impact,
            previous_withdrawal_impact,
            new_deposits,
            new_withdrawals,
            ((ratio * ratio) / e6)
        )
    }

    // Active helper used by new_accrue (no longer deprecated!)
    #[view]
    public fun calculate_gas_fee_from_index(user_last_index: u256, amount: u256): (u256, u256) acquires Gas {
        let gas_state = borrow_global<Gas>(@dev);
        let now = timestamp::now_seconds();
        
        let elapsed = if (now > gas_state.last_update) {
            ((now - gas_state.last_update) as u256)
        } else {
            0
        };
        
        let current_index = gas_state.global_gas_index + (gas_state.gas * elapsed);
        
        // Return current_index (not 0) so the caller never accidentally resets user_gas_index to 0
        if (current_index <= user_last_index) {
            return (0, current_index)
        };
        
        let index_diff = current_index - user_last_index;
        let total_fee = (amount * index_diff) / 100_000_000 / 31_536_000;
        return (total_fee, current_index)
    }

    #[view]
    public fun return_gas(): Gas acquires Gas {
        return *borrow_global<Gas>(@dev)
    }

    #[view]
    public fun return_gas_values(): (u256, u256, u64) acquires Gas {
        let gas = borrow_global_mut<Gas>(@dev);

        if (gas.gas == 0) {
            gas.gas = 500_000;
        };
        if (gas.reserve_ratio == 0) {
            gas.reserve_ratio = 50_000;
        };
        return (gas.gas, gas.reserve_ratio, gas.avg_leverage)
    }

    #[view]
    public fun get_minimum_perp_reserve_ratio(): u64 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraGas"), utf8(b"MINIMUM_PERP_RESERVE_RATIO")))
    }
    #[view]
    public fun get_max_reserve_history(): u64 {
        storage::expect_u64(storage::viewConstant(utf8(b"QiaraGas"), utf8(b"MAX_RESERVE_HISTORY")))
    }


}