use std::io::{Error, ErrorKind, Result};

use openh264::decoder::Decoder;
use openh264::formats::YUVSource;
use openh264_sys2::{dsFramePending, dsNoParamSets, dsRefLost};

pub struct H264Decoder(Decoder);

#[derive(Debug)]
pub struct DecodedFrame {
    pub rgba: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
}

impl H264Decoder {
    pub fn new() -> Result<Self> {
        Decoder::new().map(Self).map_err(Error::other)
    }

    /// Decodes an Annex-B access unit or a complete parameter-set packet.
    /// Callers must propagate the protocol timestamp separately.
    pub fn decode(&mut self, annex_b: &[u8]) -> Result<Option<DecodedFrame>> {
        if annex_b.is_empty() || annex_b.len() > i32::MAX as usize {
            return Err(Error::new(
                ErrorKind::InvalidInput,
                "invalid Annex-B packet length",
            ));
        }
        let picture = match self.0.decode(annex_b) {
            Ok(Some(picture)) => picture,
            Ok(None) => return Ok(None),
            Err(error) => {
                // Decoder::decode exposes DECODING_STATE through native_code().
                let state = error.native_code();
                let pending_or_missing = i64::from(dsFramePending | dsRefLost | dsNoParamSets);
                if state != 0 && state & !pending_or_missing == 0 {
                    return Ok(None);
                }
                return Err(Error::new(ErrorKind::InvalidData, error));
            }
        };
        let (width, height) = picture.dimensions();
        let stride = u32::try_from(width).ok().and_then(|w| w.checked_mul(4));
        let layout = stride
            .zip(u32::try_from(height).ok())
            .filter(|&(stride, height)| stride > 0 && height > 0);
        let (stride, height) = layout
            .ok_or_else(|| Error::new(ErrorKind::InvalidData, "invalid decoded dimensions"))?;
        let len = (stride as usize)
            .checked_mul(height as usize)
            .ok_or_else(|| Error::new(ErrorKind::InvalidData, "decoded image size overflows"))?;
        let mut rgba = Vec::new();
        rgba.try_reserve_exact(len).map_err(Error::other)?;
        rgba.resize(len, 0);
        picture.write_rgba8(&mut rgba);
        Ok(Some(DecodedFrame {
            rgba,
            width: width as u32,
            height,
            stride,
        }))
    }
}
