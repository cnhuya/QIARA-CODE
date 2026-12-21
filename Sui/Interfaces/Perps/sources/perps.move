module 0x0::QiaraPerpsInterfaceV1 {
    use sui::tx_context::{Self, TxContext};
    use std::string::{Self, String};
    use std::vector;
    use sui::bcs;
    use sui::clock::{Self, Clock};

    use Qiara::QiaraEventsV1::{Self as Event};

    // --- Errors ---
    const ERROR_SHARED_NAME_CANT_BE_EMPTY: u64 = 0;
    const ERROR_ASSET_CANT_BE_EMPTY: u64 = 3;
    const ERROR_INVALID_TWAP_PARAMS: u64 = 4;

    // --- Initialization ---
    fun init(_ctx: &mut TxContext) {}

    // --- Perpetuals Interface Functions ---
    public entry fun p_trade(
        shared: String,
        asset: String,
        size: u64,
        leverage: u64,
        is_long: bool,
        reserve_chain: String,
        reserve_provider: String,
        reserve_token: String,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        safety_check(&shared, &asset);

        let sender = tx_context::sender(ctx);
        let data = vector[
            Event::create_data_struct(string::utf8(b"sender"), string::utf8(b"address"), bcs::to_bytes(&sender)),
            Event::create_data_struct(string::utf8(b"shared_storage"), string::utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(string::utf8(b"asset"), string::utf8(b"string"), bcs::to_bytes(&asset)),
            Event::create_data_struct(string::utf8(b"size"), string::utf8(b"u64"), bcs::to_bytes(&size)),
            Event::create_data_struct(string::utf8(b"leverage"), string::utf8(b"u64"), bcs::to_bytes(&leverage)),
            Event::create_data_struct(string::utf8(b"is_long"), string::utf8(b"bool"), bcs::to_bytes(&is_long)),
            Event::create_data_struct(string::utf8(b"reserve_chain"), string::utf8(b"string"), bcs::to_bytes(&reserve_chain)),
            Event::create_data_struct(string::utf8(b"reserve_provider"), string::utf8(b"string"), bcs::to_bytes(&reserve_provider)),
            Event::create_data_struct(string::utf8(b"reserve_token"), string::utf8(b"string"), bcs::to_bytes(&reserve_token)),
        ];

        Event::emit_event(clock, string::utf8(b"Modular Trade"), data);
    }

    public entry fun p_change_reserve(
        shared: String,
        asset: String,
        new_reserve_chain: String,
        new_reserve_provider: String,
        new_reserve_token: String,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        safety_check(&shared, &asset);

        let sender = tx_context::sender(ctx);
        let data = vector[
            Event::create_data_struct(string::utf8(b"sender"), string::utf8(b"address"), bcs::to_bytes(&sender)),
            Event::create_data_struct(string::utf8(b"shared_storage"), string::utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(string::utf8(b"asset"), string::utf8(b"string"), bcs::to_bytes(&asset)),
            Event::create_data_struct(string::utf8(b"new_reserve_chain"), string::utf8(b"string"), bcs::to_bytes(&new_reserve_chain)),
            Event::create_data_struct(string::utf8(b"new_reserve_provider"), string::utf8(b"string"), bcs::to_bytes(&new_reserve_provider)),
            Event::create_data_struct(string::utf8(b"new_reserve_token"), string::utf8(b"string"), bcs::to_bytes(&new_reserve_token)),
        ];

        Event::emit_event(clock, string::utf8(b"Modular Reserve Change"), data);
    }

    public entry fun p_create_limit_order(
        shared: String,
        asset: String,
        size: u64,
        desired_price: u128,
        is_long: bool,
        leverage: u32,
        reserve_chain: String,
        reserve_provider: String,
        reserve_token: String,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        safety_check(&shared, &asset);

        let sender = tx_context::sender(ctx);
        let data = vector[
            Event::create_data_struct(string::utf8(b"sender"), string::utf8(b"address"), bcs::to_bytes(&sender)),
            Event::create_data_struct(string::utf8(b"shared_storage"), string::utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(string::utf8(b"asset"), string::utf8(b"string"), bcs::to_bytes(&asset)),
            Event::create_data_struct(string::utf8(b"size"), string::utf8(b"u64"), bcs::to_bytes(&size)),
            Event::create_data_struct(string::utf8(b"desired_price"), string::utf8(b"u128"), bcs::to_bytes(&desired_price)),
            Event::create_data_struct(string::utf8(b"is_long"), string::utf8(b"bool"), bcs::to_bytes(&is_long)),
            Event::create_data_struct(string::utf8(b"leverage"), string::utf8(b"u32"), bcs::to_bytes(&leverage)),
            Event::create_data_struct(string::utf8(b"reserve_chain"), string::utf8(b"string"), bcs::to_bytes(&reserve_chain)),
            Event::create_data_struct(string::utf8(b"reserve_provider"), string::utf8(b"string"), bcs::to_bytes(&reserve_provider)),
            Event::create_data_struct(string::utf8(b"reserve_token"), string::utf8(b"string"), bcs::to_bytes(&reserve_token)),
        ];

        Event::emit_event(clock, string::utf8(b"Modular Create Limit Order"), data);
    }

    public entry fun p_create_twap_order(
        shared: String,
        asset: String,
        periods: vector<u64>,
        sizes: vector<u64>,
        is_long: bool,
        leverage: u32,
        reserve_chain: String,
        reserve_provider: String,
        reserve_token: String,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        safety_check(&shared, &asset);
        let len = vector::length(&periods);
        assert!(len > 0 && len == vector::length(&sizes), ERROR_INVALID_TWAP_PARAMS);

        let sender = tx_context::sender(ctx);
        let data = vector[
            Event::create_data_struct(string::utf8(b"sender"), string::utf8(b"address"), bcs::to_bytes(&sender)),
            Event::create_data_struct(string::utf8(b"shared_storage"), string::utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(string::utf8(b"asset"), string::utf8(b"string"), bcs::to_bytes(&asset)),
            Event::create_data_struct(string::utf8(b"periods"), string::utf8(b"vector<u64>"), bcs::to_bytes(&periods)),
            Event::create_data_struct(string::utf8(b"sizes"), string::utf8(b"vector<u64>"), bcs::to_bytes(&sizes)),
            Event::create_data_struct(string::utf8(b"is_long"), string::utf8(b"bool"), bcs::to_bytes(&is_long)),
            Event::create_data_struct(string::utf8(b"leverage"), string::utf8(b"u32"), bcs::to_bytes(&leverage)),
            Event::create_data_struct(string::utf8(b"reserve_chain"), string::utf8(b"string"), bcs::to_bytes(&reserve_chain)),
            Event::create_data_struct(string::utf8(b"reserve_provider"), string::utf8(b"string"), bcs::to_bytes(&reserve_provider)),
            Event::create_data_struct(string::utf8(b"reserve_token"), string::utf8(b"string"), bcs::to_bytes(&reserve_token)),
        ];

        Event::emit_event(clock, string::utf8(b"Modular Create TWAP Order"), data);
    }

    public entry fun p_remove_limit_order(
        shared: String,
        id: u64,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        check_shared(&shared);

        let sender = tx_context::sender(ctx);
        let data = vector[
            Event::create_data_struct(string::utf8(b"sender"), string::utf8(b"address"), bcs::to_bytes(&sender)),
            Event::create_data_struct(string::utf8(b"shared_storage"), string::utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(string::utf8(b"id"), string::utf8(b"u64"), bcs::to_bytes(&id)),
        ];

        Event::emit_event(clock, string::utf8(b"Modular Remove Limit Order"), data);
    }

    public entry fun p_remove_twap_order(
        shared: String,
        id: u64,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        check_shared(&shared);

        let sender = tx_context::sender(ctx);
        let data = vector[
            Event::create_data_struct(string::utf8(b"sender"), string::utf8(b"address"), bcs::to_bytes(&sender)),
            Event::create_data_struct(string::utf8(b"shared_storage"), string::utf8(b"string"), bcs::to_bytes(&shared)),
            Event::create_data_struct(string::utf8(b"id"), string::utf8(b"u64"), bcs::to_bytes(&id)),
        ];

        Event::emit_event(clock, string::utf8(b"Modular Remove TWAP Order"), data);
    }

    // --- Validation Helpers ---
    fun check_shared(shared: &String) {
        if (string::is_empty(shared)) {
            abort ERROR_SHARED_NAME_CANT_BE_EMPTY
        };
    }

    fun safety_check(shared: &String, asset: &String) {
        check_shared(shared);
        if (string::is_empty(asset)) {
            abort ERROR_ASSET_CANT_BE_EMPTY
        };
    }
}