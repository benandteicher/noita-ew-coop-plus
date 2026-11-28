use super::{omni::OmniPeerId, world::WorldNetMessage};
use crate::net::world::world_model::{ChunkCoord, ChunkData};
use crate::{GameSettings, player_cosmetics::PlayerPngDesc};
use bitcode::{Decode, Encode};
use rustc_hash::FxHashMap;

pub(crate) type Destination = shared::Destination<OmniPeerId>;

pub(crate) struct MessageRequest<T> {
    pub(crate) reliability: tangled::Reliability,
    pub(crate) dst: Destination,
    pub(crate) msg: T,
}

#[derive(Debug, Decode, Encode, Clone)]
pub(crate) enum NetMsg {
    Welcome,
    RequestMods,
    Mods { mods: Vec<String> },
    EndRun,
    Kick,
    PeerDisconnected { id: OmniPeerId },
    StartGame { settings: GameSettings, init: bool },
    ModRaw { data: Vec<u8> },
    ModCompressed { data: Vec<u8> },
    WorldMessage(WorldNetMessage),
    PlayerColor(PlayerPngDesc, bool, Option<OmniPeerId>, String),
    RemoteMsg(shared::RemoteMessage),
    ForwardDesToProxy(shared::des::DesToProxy),
    ForwardProxyToDes(shared::des::ProxyToDes),
    NoitaDisconnected,
    Flags(String),
    RespondFlagNormal(String, bool),
    RespondFlagSlow(usize, bool),
    RespondFlagMoon(i32, i32, bool),
    PlayerPosition(i32, i32, bool, bool),
    RespondFlagStevari(i32, i32, OmniPeerId),
    AudioData(Vec<Vec<u8>>, bool, i32, i32, f32),
    MapData(FxHashMap<ChunkCoord, ChunkData>),
    MatData(FxHashMap<u16, u32>),
    /// Authoritative host rules/launch permission; unlike StartGame this does
    /// not reset terrain, entities, flags, income or revival state.
    SessionRules(crate::bookkeeping::run_settings::RuleAdvertisement),
    /// A natural game-over in the host's already-agreed run. The old guest
    /// game may still be on its score screen when later rules are advertised.
    RunWiped { run_id: u64, rules_id: u64 },
}

impl From<MessageRequest<WorldNetMessage>> for MessageRequest<NetMsg> {
    fn from(value: MessageRequest<WorldNetMessage>) -> Self {
        Self {
            msg: NetMsg::WorldMessage(value.msg),
            reliability: value.reliability,
            dst: value.dst,
        }
    }
}
