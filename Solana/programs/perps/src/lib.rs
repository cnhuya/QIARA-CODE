use anchor_lang::prelude::*;
use events;

declare_id!("4pZ2ZAaHovn71bBCUr2VrPVzdBmJXAeuxAbnpDqpgcmv");

#[program]
pub mod perps_interface {
    use super::*;

    pub fn p_trade(ctx: Context<PerpsAction>, params: TradeParams) -> Result<()> {
        require!(!params.shared.is_empty(), PerpsError::SharedNameEmpty);
        require!(!params.asset.is_empty(), PerpsError::AssetEmpty);

        let sender = ctx.accounts.sender.key();
        let data = vec![
            events::create_data_struct("sender".to_string(), "address".to_string(), sender.to_bytes().to_vec()),
            events::create_data_struct("shared_storage".to_string(), "string".to_string(), params.shared.into_bytes()),
            events::create_data_struct("asset".to_string(), "string".to_string(), params.asset.into_bytes()),
            events::create_data_struct("size".to_string(), "u64".to_string(), params.size.to_le_bytes().to_vec()),
            events::create_data_struct("leverage".to_string(), "u64".to_string(), params.leverage.to_le_bytes().to_vec()),
            events::create_data_struct("is_long".to_string(), "bool".to_string(), vec![if params.is_long { 1 } else { 0 }]),
            events::create_data_struct("reserve_chain".to_string(), "string".to_string(), params.reserve_chain.into_bytes()),
            events::create_data_struct("reserve_provider".to_string(), "string".to_string(), params.reserve_provider.into_bytes()),
            events::create_data_struct("reserve_token".to_string(), "string".to_string(), params.reserve_token.into_bytes()),
        ];

        events::emit_event("Modular Trade".to_string(), data)?;
        Ok(())
    }

    pub fn p_change_reserve(ctx: Context<PerpsAction>, params: ChangeReserveParams) -> Result<()> {
        require!(!params.shared.is_empty(), PerpsError::SharedNameEmpty);
        require!(!params.asset.is_empty(), PerpsError::AssetEmpty);

        let sender = ctx.accounts.sender.key();
        let data = vec![
            events::create_data_struct("sender".to_string(), "address".to_string(), sender.to_bytes().to_vec()),
            events::create_data_struct("shared_storage".to_string(), "string".to_string(), params.shared.into_bytes()),
            events::create_data_struct("asset".to_string(), "string".to_string(), params.asset.into_bytes()),
            events::create_data_struct("new_reserve_chain".to_string(), "string".to_string(), params.new_reserve_chain.into_bytes()),
            events::create_data_struct("new_reserve_provider".to_string(), "string".to_string(), params.new_reserve_provider.into_bytes()),
            events::create_data_struct("new_reserve_token".to_string(), "string".to_string(), params.new_reserve_token.into_bytes()),
        ];

        events::emit_event("Modular Reserve Change".to_string(), data)?;
        Ok(())
    }

    pub fn p_create_limit_order(
        ctx: Context<PerpsAction>,
        params: CreateLimitOrderParams,
    ) -> Result<()> {
        require!(!params.shared.is_empty(), PerpsError::SharedNameEmpty);

        let sender = ctx.accounts.sender.key();
        let data = vec![
            events::create_data_struct("sender".to_string(), "address".to_string(), sender.to_bytes().to_vec()),
            events::create_data_struct("shared".to_string(), "string".to_string(), params.shared.into_bytes()),
            events::create_data_struct("asset".to_string(), "string".to_string(), params.asset.into_bytes()),
            events::create_data_struct("size".to_string(), "u256".to_string(), u64_to_u256_le(params.size)),
            events::create_data_struct("leverage".to_string(), "u256".to_string(), u32_to_u256_le(params.leverage)),
            events::create_data_struct("isLong".to_string(), "bool".to_string(), vec![if params.is_long { 1 } else { 0 }]),
            events::create_data_struct("desired_price".to_string(), "u256".to_string(), u128_to_u256_le(params.desired_price)),
            events::create_data_struct("reserve_chain".to_string(), "string".to_string(), params.reserve_chain.into_bytes()),
            events::create_data_struct("reserve_provider".to_string(), "string".to_string(), params.reserve_provider.into_bytes()),
            events::create_data_struct("reserve_token".to_string(), "string".to_string(), params.reserve_token.into_bytes()),
        ];

        events::emit_event("Limit Order Created".to_string(), data)?;
        Ok(())
    }

    pub fn p_create_twap_order(
        ctx: Context<PerpsAction>,
        params: CreateTwapOrderParams,
    ) -> Result<()> {
        require!(!params.shared.is_empty(), PerpsError::SharedNameEmpty);
        require!(
            !params.periods.is_empty() && params.periods.len() == params.sizes.len(),
            PerpsError::InvalidTwapParams
        );

        let sender = ctx.accounts.sender.key();
        let data = vec![
            events::create_data_struct("sender".to_string(), "address".to_string(), sender.to_bytes().to_vec()),
            events::create_data_struct("shared".to_string(), "string".to_string(), params.shared.into_bytes()),
            events::create_data_struct("asset".to_string(), "string".to_string(), params.asset.into_bytes()),
            events::create_data_struct("leverage".to_string(), "u256".to_string(), u32_to_u256_le(params.leverage)),
            events::create_data_struct("isLong".to_string(), "bool".to_string(), vec![if params.is_long { 1 } else { 0 }]),
            events::create_data_struct("periods".to_string(), "vector<u64>".to_string(), vec_u64_to_bcs(&params.periods)),
            events::create_data_struct("sizes".to_string(), "vector<u64>".to_string(), vec_u64_to_bcs(&params.sizes)),
            events::create_data_struct("reserve_chain".to_string(), "string".to_string(), params.reserve_chain.into_bytes()),
            events::create_data_struct("reserve_provider".to_string(), "string".to_string(), params.reserve_provider.into_bytes()),
            events::create_data_struct("reserve_token".to_string(), "string".to_string(), params.reserve_token.into_bytes()),
        ];

        events::emit_event("Modular TWAP Order Created".to_string(), data)?;
        Ok(())
    }

    pub fn p_remove_limit_order(
        ctx: Context<PerpsAction>,
        shared: String,
        id: u64,
    ) -> Result<()> {
        require!(!shared.is_empty(), PerpsError::SharedNameEmpty);

        let sender = ctx.accounts.sender.key();
        let data = vec![
            events::create_data_struct("sender".to_string(), "address".to_string(), sender.to_bytes().to_vec()),
            events::create_data_struct("id".to_string(), "u256".to_string(), u64_to_u256_le(id)),
            events::create_data_struct("shared".to_string(), "string".to_string(), shared.into_bytes()),
        ];

        events::emit_event("Modular Limit Order Deleted".to_string(), data)?;
        Ok(())
    }

    pub fn p_remove_twap_order(
        ctx: Context<PerpsAction>,
        shared: String,
        id: u64,
    ) -> Result<()> {
        require!(!shared.is_empty(), PerpsError::SharedNameEmpty);

        let sender = ctx.accounts.sender.key();
        let data = vec![
            events::create_data_struct("sender".to_string(), "address".to_string(), sender.to_bytes().to_vec()),
            events::create_data_struct("id".to_string(), "u256".to_string(), u64_to_u256_le(id)),
            events::create_data_struct("shared".to_string(), "string".to_string(), shared.into_bytes()),
        ];

        events::emit_event("Modular TWAP Order Deleted".to_string(), data)?;
        Ok(())
    }
}

// --- BCS Encoding Helpers (matching Move BCS layout) ---
fn u32_to_u256_le(v: u32) -> Vec<u8> {
    let mut out = vec![0u8; 32];
    out[..4].copy_from_slice(&v.to_le_bytes());
    out
}

fn u64_to_u256_le(v: u64) -> Vec<u8> {
    let mut out = vec![0u8; 32];
    out[..8].copy_from_slice(&v.to_le_bytes());
    out
}

fn u128_to_u256_le(v: u128) -> Vec<u8> {
    let mut out = vec![0u8; 32];
    out[..16].copy_from_slice(&v.to_le_bytes());
    out
}

fn vec_u64_to_bcs(items: &[u64]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + items.len() * 8);
    let mut len = items.len();
    loop {
        let byte = (len & 0x7f) as u8;
        len >>= 7;
        if len == 0 {
            out.push(byte);
            break;
        }
        out.push(byte | 0x80);
    }
    for &item in items {
        out.extend_from_slice(&item.to_le_bytes());
    }
    out
}

// --- Instruction Parameter Structs ---
#[derive(AnchorSerialize, AnchorDeserialize, Clone, Debug)]
pub struct TradeParams {
    pub shared: String,
    pub asset: String,
    pub size: u64,
    pub leverage: u64,
    pub is_long: bool,
    pub reserve_chain: String,
    pub reserve_provider: String,
    pub reserve_token: String,
}

#[derive(AnchorSerialize, AnchorDeserialize, Clone, Debug)]
pub struct ChangeReserveParams {
    pub shared: String,
    pub asset: String,
    pub new_reserve_chain: String,
    pub new_reserve_provider: String,
    pub new_reserve_token: String,
}

#[derive(AnchorSerialize, AnchorDeserialize, Clone, Debug)]
pub struct CreateLimitOrderParams {
    pub shared: String,
    pub asset: String,
    pub size: u64,
    pub desired_price: u128,
    pub is_long: bool,
    pub leverage: u32,
    pub reserve_chain: String,
    pub reserve_provider: String,
    pub reserve_token: String,
}

#[derive(AnchorSerialize, AnchorDeserialize, Clone, Debug)]
pub struct CreateTwapOrderParams {
    pub shared: String,
    pub asset: String,
    pub periods: Vec<u64>,
    pub sizes: Vec<u64>,
    pub is_long: bool,
    pub leverage: u32,
    pub reserve_chain: String,
    pub reserve_provider: String,
    pub reserve_token: String,
}

// --- Accounts Context ---
#[derive(Accounts)]
pub struct PerpsAction<'info> {
    #[account(mut)]
    pub sender: Signer<'info>,
}

// --- Errors ---
#[error_code]
pub enum PerpsError {
    #[msg("Shared storage name cannot be empty")]
    SharedNameEmpty,
    #[msg("Asset name cannot be empty")]
    AssetEmpty,
    #[msg("TWAP periods and sizes must be non-empty and equal length")]
    InvalidTwapParams,
}