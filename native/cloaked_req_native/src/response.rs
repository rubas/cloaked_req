use rustler::types::binary::NewBinary;
use rustler::{Encoder, Env, NifMap, Term};
use wreq::header::HeaderValue;

/// A response header value as the raw bytes the server sent, so a Latin-1
/// value such as a `content-disposition` file name reaches Elixir unchanged.
#[derive(Debug)]
pub struct RawHeaderValue(pub HeaderValue);

impl Encoder for RawHeaderValue {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        NewBinary::from_slice(env, self.0.as_bytes()).into()
    }
}

#[derive(Debug, NifMap)]
#[rustler(encode)]
pub struct NativeResponseMeta {
    pub status: u16,
    pub headers: Vec<(String, RawHeaderValue)>,
}
