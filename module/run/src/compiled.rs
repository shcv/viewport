//! With code that `vp-compile` made. This and that program are all that knows
//! which compiler it is.
use crate::{App, FUEL, MOST_MEMORY, State, TOO_LONG, missing};
use wasmtime::{
    Caller, Engine, Error, Extern, Linker, Memory, Module, Store, StoreLimits, StoreLimitsBuilder,
    Trap as TrapCode, TypedFunc,
};

struct Inside {
    state: State,
    limits: StoreLimits,
}

pub struct Compiled {
    store: Store<Inside>,
    memory: Memory,
    start: TypedFunc<(), ()>,
    buffer: TypedFunc<u32, u32>,
    receive: TypedFunc<(u32, u32, u32), ()>,
    wake: TypedFunc<(), ()>,
}

/// `path` has to be of a file that `vp-compile` made for `vp`: this runs what is
/// in it. Fails if that was another version, or for another processor.
pub fn load(path: &[u8]) -> Result<Module, String> {
    use std::os::unix::ffi::OsStrExt;
    let engine = crate::settings::engine().map_err(|e| e.to_string())?;
    unsafe { Module::deserialize_file(&engine, std::ffi::OsStr::from_bytes(path)) }
        .map_err(|e| format!("{e:#}"))
}

impl Compiled {
    pub fn new(module: &Module, state: State) -> Result<Self, String> {
        let engine = module.engine();
        let limits = StoreLimitsBuilder::new()
            .memory_size(MOST_MEMORY)
            .memories(1)
            .tables(4)
            .table_elements(1 << 20)
            .instances(1)
            .build();
        let mut store = Store::new(engine, Inside { state, limits });
        store.limiter(|s| &mut s.limits);
        store.set_fuel(FUEL).unwrap();
        let instance = offer(engine)
            .and_then(|l| l.instantiate(&mut store, module))
            .map_err(explain)?;
        Ok(Self {
            memory: instance
                .get_memory(&mut store, "memory")
                .ok_or_else(|| missing("memory"))?,
            start: instance
                .get_typed_func(&mut store, "vp_start")
                .map_err(|_| missing("vp_start"))?,
            buffer: instance
                .get_typed_func(&mut store, "vp_buffer")
                .map_err(|_| missing("vp_buffer"))?,
            receive: instance
                .get_typed_func(&mut store, "vp_receive")
                .map_err(|_| missing("vp_receive"))?,
            wake: instance
                .get_typed_func(&mut store, "vp_wake")
                .map_err(|_| missing("vp_wake"))?,
            store,
        })
    }
}

impl App for Compiled {
    fn state(&mut self) -> &mut State {
        &mut self.store.data_mut().state
    }

    fn start(&mut self) -> Result<(), String> {
        self.store.set_fuel(FUEL).unwrap();
        self.start.call(&mut self.store, ()).map_err(explain)
    }

    fn receive(&mut self, kind: u8, id: u32, data: &[u8]) -> Result<(), String> {
        self.store.set_fuel(FUEL).unwrap();
        let at = self
            .buffer
            .call(&mut self.store, data.len() as u32)
            .map_err(explain)?;
        self.memory
            .write(&mut self.store, at as usize, data)
            .map_err(|_| "it failed: vp_buffer gave no room")?;
        self.receive
            .call(&mut self.store, (u32::from(kind), id, data.len() as u32))
            .map_err(explain)
    }

    fn wake(&mut self) -> Result<(), String> {
        self.store.set_fuel(FUEL).unwrap();
        self.wake.call(&mut self.store, ()).map_err(explain)
    }
}

fn offer(engine: &Engine) -> Result<Linker<Inside>, Error> {
    let mut linker = Linker::new(engine);
    linker.func_wrap(
        "viewport",
        "send",
        |mut caller: Caller<Inside>, kind: u32, id: u32, at: u32, len: u32| -> Result<(), Error> {
            let memory = caller
                .get_export("memory")
                .and_then(Extern::into_memory)
                .ok_or_else(|| Error::msg("no memory"))?;
            let (bytes, inside) = memory.data_and_store_mut(&mut caller);
            inside
                .state
                .send(bytes, kind, id, at, len)
                .map_err(Error::msg)
        },
    )?;
    linker.func_wrap("viewport", "now", |caller: Caller<Inside>| {
        caller.data().state.now()
    })?;
    linker.func_wrap("viewport", "date", |caller: Caller<Inside>| {
        caller.data().state.date()
    })?;
    linker.func_wrap(
        "viewport",
        "wake",
        |mut caller: Caller<Inside>, after: f64| caller.data_mut().state.wake(after),
    )?;
    Ok(linker)
}

fn explain(e: Error) -> String {
    match e.downcast_ref::<TrapCode>() {
        Some(TrapCode::OutOfFuel) => TOO_LONG.into(),
        Some(code) => format!("it failed: {code}"),
        None => format!("it failed: {e}"),
    }
}
