//! Without code for this computer: slower, and with less that can go wrong.
use crate::{App, FUEL, MOST_MEMORY, State, TOO_LONG, missing};
use wasmi::{
    Caller, Config, Engine, Error, Extern, Linker, Memory, Module, Store, StoreLimits,
    StoreLimitsBuilder, TrapCode, TypedFunc,
};

struct Inside {
    state: State,
    limits: StoreLimits,
}

pub struct Interpreted {
    store: Store<Inside>,
    memory: Memory,
    start: TypedFunc<(), ()>,
    buffer: TypedFunc<u32, u32>,
    receive: TypedFunc<(u32, u32, u32), ()>,
    wake: TypedFunc<(), ()>,
}

impl Interpreted {
    pub fn new(bytes: &[u8], state: State) -> Result<Self, String> {
        let mut config = Config::default();
        config.consume_fuel(true);
        // The same kinds of modules as the compiler takes (settings.rs).
        config
            .wasm_multi_memory(false)
            .wasm_memory64(false)
            .wasm_tail_call(false)
            .wasm_relaxed_simd(false);
        let engine = Engine::new(&config);
        let module =
            Module::new(&engine, bytes).map_err(|e| format!("not a module that can run: {e}"))?;
        let limits = StoreLimitsBuilder::new()
            .memory_size(MOST_MEMORY)
            .memories(1)
            .tables(4)
            .table_elements(1 << 20)
            .instances(1)
            .build();
        let mut store = Store::new(&engine, Inside { state, limits });
        store.limiter(|s| &mut s.limits);
        store.set_fuel(FUEL).unwrap();
        let instance = offer(&engine)
            .and_then(|l| l.instantiate_and_start(&mut store, &module))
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

impl App for Interpreted {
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
                .ok_or_else(|| Error::new("no memory"))?;
            let (bytes, inside) = memory.data_and_store_mut(&mut caller);
            inside
                .state
                .send(bytes, kind, id, at, len)
                .map_err(Error::new)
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
    match e.as_trap_code() {
        Some(TrapCode::OutOfFuel) => TOO_LONG.into(),
        Some(code) => format!("it failed: {code}"),
        None => format!("it failed: {e}"),
    }
}
