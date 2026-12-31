//! Lo que hace un objeto cuando se juega.

/// En el orden de los botones del panel (`crates/kernels/native/side.zig`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u32)]
pub enum RoleKind {
    #[default]
    None,
    /// Da vueltas: `speed` grados por segundo.
    Spin,
    /// Va y viene: `amount` metros, y tarda `speed` segundos.
    Shuttle,
    /// Se recoge al tocarlo y da `amount` puntos.
    Treasure,
    /// Lanza `amount` metros hacia arriba a quien lo pisa.
    Spring,
    /// Quien lo toca vuelve al principio.
    Danger,
    /// Se gana al llegar.
    Goal,
    /// Se ve, pero se pasa a través.
    Ghost,
    /// Se nada dentro. Si es plano, en todo lo que hay debajo.
    Water,
}

pub(crate) const KINDS: [RoleKind; 9] = [
    RoleKind::None,
    RoleKind::Spin,
    RoleKind::Shuttle,
    RoleKind::Treasure,
    RoleKind::Spring,
    RoleKind::Danger,
    RoleKind::Goal,
    RoleKind::Ghost,
    RoleKind::Water,
];

/// Es la estructura `Role` del núcleo.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Role {
    pub kind: RoleKind,
    /// 0, 1 y 2 son X, Y y Z.
    pub axis: u32,
    pub amount: f32,
    pub speed: f32,
}

impl Default for Role {
    fn default() -> Self {
        Role { kind: RoleKind::None, axis: 1, amount: 0.0, speed: 0.0 }
    }
}

impl Role {
    /// Con valores normales para lo que es.
    pub fn new(kind: RoleKind) -> Role {
        let role = Role { kind, ..Role::default() };
        match kind {
            RoleKind::Spin => Role { speed: 90.0, ..role },
            RoleKind::Shuttle => Role { axis: 0, amount: 3.0, speed: 4.0, ..role },
            RoleKind::Treasure => Role { amount: 1.0, ..role },
            RoleKind::Spring => Role { amount: 3.0, ..role },
            _ => role,
        }
    }

    /// Si no hay que chocar con él.
    pub fn is_airy(&self) -> bool {
        matches!(self.kind, RoleKind::Treasure | RoleKind::Danger | RoleKind::Goal | RoleKind::Ghost | RoleKind::Water)
    }

    pub(crate) fn to_values(self) -> (u32, u32, [f32; 2]) {
        (self.kind as u32, self.axis, [self.amount, self.speed])
    }

    /// El revisor de archivos ya ha comprobado los dos primeros.
    pub(crate) fn from_values((kind, axis, [amount, speed]): (u32, u32, [f32; 2])) -> Role {
        Role { kind: KINDS[kind as usize], axis, amount, speed }
    }
}
