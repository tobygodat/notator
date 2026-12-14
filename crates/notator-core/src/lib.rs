//! Notator Core: ultra-low-latency Rust ink engine, shape/scribble geometry,
//! compact binary stroke codec, SQLite WAL persistence, and panic-safe C ABI.

pub mod autosave;
pub mod codec;
pub mod document;
pub mod ffi;
pub mod filter;
pub mod scribble;
pub mod shape;
pub mod spatial;
pub mod spline;
pub mod sqlite;
pub mod storage;
pub mod sync;
pub mod tessellate;
pub mod types;
