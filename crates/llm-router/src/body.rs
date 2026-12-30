// Incremental response-body decoder. The engines behind the shim answer with
// one of three framings — Content-Length, chunked (SSE), or close-delimited —
// and http.client decoded all of them before read1(); this reproduces that so
// the proxy forwards a normal body and absorbs metrics from DECODED bytes
// (chunk-size lines must never reach the usage regexes).
use std::io::{Read, Result};

use crate::pyint::parse_python_int;

pub enum Mode {
    /// Content-Length: exactly `total` bytes.
    Length { remaining: usize },
    /// Transfer-Encoding: chunked.
    Chunked,
    /// No framing headers: read to EOF.
    Close,
    /// Body finished (last chunk + trailer seen).
    Done,
}

pub struct BodyStream {
    mode: Mode,
    buf: Vec<u8>,
    filled: usize,        // bytes currently in buf
    start: usize,         // first unconsumed byte
    chunk_left: usize,    // chunked: data bytes still to read this chunk
    chunk_end: bool,      // chunked: payload ended; CRLF is consumed on the next read1()
    trailer: bool,        // chunked: past the last chunk, consuming trailers
    trailer_lines: usize, // chunked: CPython's _MAXHEADERS bound
    short_read: bool,     // length mode hit EOF before Content-Length was satisfied
}

impl BodyStream {
    /// Decide the framing exactly like CPython's `HTTPResponse.begin()`:
    /// chunked (the FIRST transfer-encoding header, lowercased, equal to
    /// "chunked" — no trimming; header values arrive already lstripped by the
    /// head reader, exactly as email's header_source_parse does) WINS over
    /// Content-Length; 204/304/1xx/HEAD have no body; a negative or
    /// unparseable Content-Length is ignored; else read to EOF.
    pub fn from_headers(headers: &[httparse::Header], status: u16, method: &str) -> Self {
        let chunked = headers
            .iter()
            .find(|h| h.name.eq_ignore_ascii_case("transfer-encoding"))
            .is_some_and(|h| h.value.eq_ignore_ascii_case(b"chunked"));
        let cl = if chunked {
            None // RFC 2616 §4.4 #3: ignore Content-Length when chunked
        } else {
            headers
                .iter()
                .find(|h| h.name.eq_ignore_ascii_case("content-length"))
                .and_then(|h| std::str::from_utf8(h.value).ok())
                // Python: int(length), including underscores and arbitrary
                // precision. Negative values are dropped; positive overflow
                // stays length-delimited instead of becoming close-delimited.
                .and_then(|s| parse_python_int(s, 10))
                .filter(|n| !n.is_negative())
                .and_then(|n| n.to_usize_saturating())
        };
        let mode = if chunked {
            Mode::Chunked
        } else if status == 204
            || status == 304
            || (100..200).contains(&status)
            || method.eq_ignore_ascii_case("HEAD")
        {
            Mode::Length { remaining: 0 }
        } else if let Some(n) = cl {
            Mode::Length { remaining: n }
        } else {
            Mode::Close
        };
        BodyStream {
            mode,
            buf: Vec::with_capacity(64 * 1024),
            filled: 0,
            start: 0,
            chunk_left: 0,
            chunk_end: false,
            trailer: false,
            trailer_lines: 0,
            short_read: false,
        }
    }

    /// Drop the consumed prefix so a long stream does not grow the buffer
    /// without bound (Python's socket makefile does the same by discarding).
    fn compact(&mut self) {
        if self.start > 0 {
            self.buf.drain(..self.start);
            self.filled -= self.start;
            self.start = 0;
        }
    }

    /// Make at least one byte (or EOF) available, reading from the stream.
    /// Ok(false) means EOF was hit.
    fn fill_one<R: Read>(&mut self, stream: &mut R) -> Result<bool> {
        if self.filled == self.start {
            self.compact();
            if self.buf.len() < 64 * 1024 {
                self.buf.resize(64 * 1024, 0);
            }
            let n = stream.read(&mut self.buf[..64 * 1024])?;
            if n == 0 {
                return Ok(false);
            }
            self.filled = n;
            self.start = 0;
        }
        Ok(true)
    }

    /// Next decoded chunk, or None at end of body.
    ///
    /// Length mode has true read1() semantics: it returns the bytes already
    /// available (one blocking read when the buffer is empty), never blocking
    /// for the full 64 KiB — the Python comment in _proxy() calls this out
    /// explicitly for trickling upstreams. Chunked mode likewise returns
    /// available payload immediately; only the next call consumes the chunk's
    /// trailing CRLF and reads the next size line.
    pub fn next<R: Read>(&mut self, stream: &mut R) -> Result<Option<Vec<u8>>> {
        match self.mode {
            Mode::Done => Ok(None),
            Mode::Length { remaining } => {
                if remaining == 0 {
                    self.mode = Mode::Done;
                    return Ok(None);
                }
                let want = remaining.min(64 * 1024);
                if !self.fill_one(stream)? {
                    // read1() forwards partial bytes and ends; a full
                    // read_response() can inspect this flag and reject the
                    // short body like HTTPResponse.read()'s IncompleteRead.
                    self.short_read = true;
                    self.mode = Mode::Done;
                    return Ok(None);
                }
                let avail = (self.filled - self.start).min(want);
                let chunk = self.buf[self.start..self.start + avail].to_vec();
                self.start += avail;
                let remaining = remaining - avail;
                if remaining == 0 {
                    self.mode = Mode::Done;
                } else {
                    self.mode = Mode::Length { remaining };
                }
                Ok(Some(chunk))
            }
            Mode::Chunked => {
                loop {
                    if self.trailer {
                        // _read_and_discard_trailer: LF and CRLF blank lines
                        // both terminate; EOF without a trailer is tolerated.
                        let Some(line) = self.take_line(stream)? else {
                            self.mode = Mode::Done;
                            return Ok(None);
                        };
                        if line == b"\n" || line == b"\r\n" {
                            self.mode = Mode::Done;
                            return Ok(None);
                        }
                        self.trailer_lines += 1;
                        if self.trailer_lines > 100 {
                            return Err(std::io::Error::other("got more than 100 trailers"));
                        }
                        continue;
                    }
                    // _get_chunk_left() discards the previous chunk's CRLF
                    // only when the NEXT read1() asks for more data. Do not
                    // wait for it here: returning the payload immediately is
                    // what keeps a trickling SSE response flowing.
                    if self.chunk_end {
                        if !self.fill_more(stream, 2)? {
                            return Err(std::io::Error::other("EOF after chunk data"));
                        }
                        self.start += 2; // _safe_read(2): any two bytes
                        self.chunk_end = false;
                    }
                    if self.chunk_left == 0 {
                        // _read_next_chunk_size uses readline(), so LF-only
                        // lines are legal too. CPython strips extensions at
                        // the first ';' and lets int(..., 16) trim whitespace.
                        let Some(line) = self.take_line(stream)? else {
                            return Err(std::io::Error::other("EOF in chunk size"));
                        };
                        let end = line.iter().position(|&b| b == b';').unwrap_or(line.len());
                        let size = parse_chunk_size(&line[..end])
                            .ok_or_else(|| std::io::Error::other("bad chunk size"))?;
                        if size == 0 {
                            self.trailer = true;
                            continue;
                        }
                        self.chunk_left = size;
                    }
                    // Chunk data: read1() semantics — return whatever arrived
                    // (up to 64 KiB), never blocking for the whole chunk.
                    if !self.fill_more(stream, 1)? {
                        return Err(std::io::Error::other("EOF in chunk data"));
                    }
                    let avail = self.filled - self.start;
                    let n = self.chunk_left.min(64 * 1024).min(avail);
                    let chunk = self.buf[self.start..self.start + n].to_vec();
                    self.start += n;
                    self.chunk_left -= n;
                    if self.chunk_left == 0 {
                        self.chunk_end = true;
                    }
                    return Ok(Some(chunk));
                }
            }
            Mode::Close => {
                // Yield whatever is available; None only at EOF with nothing.
                if self.filled == self.start && !self.fill_one(stream)? {
                    self.mode = Mode::Done;
                    return Ok(None);
                }
                let chunk = self.buf[self.start..self.filled].to_vec();
                self.start = self.filled;
                Ok(Some(chunk))
            }
        }
    }

    /// Whether a full response read ended cleanly. Proxy read1() callers may
    /// still forward a partial length-delimited body; probe callers must not.
    pub fn complete(&self) -> bool {
        matches!(&self.mode, Mode::Done) && !self.short_read
    }

    /// Make at least `want` unconsumed bytes available (blocking). Ok(false)
    /// means EOF was hit before `want` bytes.
    fn fill_more<R: Read>(&mut self, stream: &mut R, want: usize) -> Result<bool> {
        while self.filled - self.start < want {
            if self.start > 0 && self.buf.len() - self.filled < 64 * 1024 {
                self.compact();
            }
            if self.buf.len() < self.filled + 64 * 1024 {
                self.buf.resize(self.filled + 64 * 1024, 0);
            }
            let n = stream.read(&mut self.buf[self.filled..self.filled + 64 * 1024])?;
            if n == 0 {
                return Ok(false);
            }
            self.filled += n;
        }
        Ok(true)
    }

    /// readline(_MAXLINE + 1), including an unterminated final line at EOF.
    /// None means no bytes remained; the caller distinguishes chunk sizes
    /// (an error) from trailers (a clean end).
    fn take_line<R: Read>(&mut self, stream: &mut R) -> Result<Option<Vec<u8>>> {
        loop {
            if let Some(p) = self.find_lf() {
                let end = p + 1;
                if end - self.start > 65_536 {
                    return Err(std::io::Error::other("line too long"));
                }
                let line = self.buf[self.start..end].to_vec();
                self.start = end;
                return Ok(Some(line));
            }
            if self.filled - self.start > 65_536 {
                return Err(std::io::Error::other("line too long"));
            }
            if !self.fill_more(stream, 1)? {
                if self.filled == self.start {
                    return Ok(None);
                }
                let line = self.buf[self.start..self.filled].to_vec();
                self.start = self.filled;
                return Ok(Some(line));
            }
        }
    }

    fn find_lf(&self) -> Option<usize> {
        (self.start..self.filled).find(|&i| self.buf[i] == b'\n')
    }
}

/// CPython's int(line, 16), including the 0x_ prefix form. Negative chunk
/// sizes and integer overflow remain safe deviations.
fn parse_chunk_size(line: &[u8]) -> Option<usize> {
    let text = String::from_utf8_lossy(line);
    let value = parse_python_int(&text, 16)?;
    if value.is_negative() {
        return None;
    }
    value.to_usize_checked()
}

#[cfg(test)]
mod tests {
    use super::*;
    use httparse::Header;
    use std::io::Cursor;

    fn hdr<'a>(name: &'a [u8], value: &'a [u8]) -> Header<'a> {
        Header {
            name: std::str::from_utf8(name).unwrap(),
            value,
        }
    }

    #[test]
    fn chunked_wins_over_content_length() {
        let hs = vec![
            hdr(b"transfer-encoding", b"chunked"),
            hdr(b"content-length", b"999"),
        ];
        let mut bs = BodyStream::from_headers(&hs, 200, "GET");
        assert!(matches!(bs.mode, Mode::Chunked));
        let data = b"5\r\nhello\r\n0\r\n\r\n".to_vec();
        let mut cur = Cursor::new(data);
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"hello".to_vec());
        assert!(bs.next(&mut cur).unwrap().is_none());
    }

    #[test]
    fn first_te_header_wins_and_must_match_exactly() {
        // A later "chunked" TE does not rescue an earlier non-chunked one
        // (Python's headers.get() returns the FIRST value).
        let hs = vec![
            hdr(b"transfer-encoding", b"identity"),
            hdr(b"transfer-encoding", b"chunked"),
        ];
        let bs = BodyStream::from_headers(&hs, 200, "GET");
        assert!(matches!(bs.mode, Mode::Close));
        // And "chunked-ish" values are not chunked either.
        let hs = vec![hdr(b"transfer-encoding", b"chunky")];
        let bs = BodyStream::from_headers(&hs, 200, "GET");
        assert!(matches!(bs.mode, Mode::Close));
    }

    #[test]
    fn head_204_304_and_1xx_have_no_body() {
        for status in [204u16, 304, 100, 199] {
            let hs = vec![hdr(b"content-length", b"99")];
            let bs = BodyStream::from_headers(&hs, status, "GET");
            assert!(matches!(bs.mode, Mode::Length { remaining: 0 }));
        }
        // HEAD always.
        let hs = vec![hdr(b"content-length", b"99")];
        let bs = BodyStream::from_headers(&hs, 200, "HEAD");
        assert!(matches!(bs.mode, Mode::Length { remaining: 0 }));
    }

    #[test]
    fn negative_and_unparseable_content_length_ignored() {
        let hs = vec![hdr(b"content-length", b"-5")];
        let bs = BodyStream::from_headers(&hs, 200, "GET");
        assert!(matches!(bs.mode, Mode::Close));
        let hs = vec![hdr(b"content-length", b"not-a-number")];
        let bs = BodyStream::from_headers(&hs, 200, "GET");
        assert!(matches!(bs.mode, Mode::Close));
    }

    #[test]
    fn content_length_uses_python_integer_syntax_and_saturation() {
        let hs = vec![hdr(b"content-length", b"1_0")];
        let bs = BodyStream::from_headers(&hs, 200, "GET");
        assert!(matches!(bs.mode, Mode::Length { remaining: 10 }));
        let hs = vec![hdr(b"content-length", b"123456789012345678901234567890")];
        let bs = BodyStream::from_headers(&hs, 200, "GET");
        assert!(matches!(
            bs.mode,
            Mode::Length {
                remaining: usize::MAX
            }
        ));
    }

    #[test]
    fn length_mode_reads_to_end() {
        let hs = vec![hdr(b"content-length", b"5")];
        let mut bs = BodyStream::from_headers(&hs, 200, "GET");
        let mut cur = Cursor::new(b"hello".to_vec());
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"hello".to_vec());
        assert!(bs.next(&mut cur).unwrap().is_none());
    }

    #[test]
    fn length_mode_eof_forwards_partial_then_ends() {
        // read1() semantics: partial bytes are forwarded, EOF ends the body
        // without raising (the proxy just stops).
        let hs = vec![hdr(b"content-length", b"99")];
        let mut bs = BodyStream::from_headers(&hs, 200, "GET");
        let mut cur = Cursor::new(b"par".to_vec());
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"par".to_vec());
        assert!(bs.next(&mut cur).unwrap().is_none());
    }

    #[test]
    fn close_mode_reads_to_eof() {
        let hs = vec![];
        let mut bs = BodyStream::from_headers(&hs, 200, "GET");
        let mut cur = Cursor::new(b"abc".to_vec());
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"abc".to_vec());
        assert!(bs.next(&mut cur).unwrap().is_none());
    }

    #[test]
    fn chunked_trailer_is_discarded() {
        let hs = vec![hdr(b"transfer-encoding", b"chunked")];
        let mut bs = BodyStream::from_headers(&hs, 200, "GET");
        let data = b"3\r\nabc\r\n5\r\ndefgh\r\n0\r\nX-Trail: 1\r\n\r\n".to_vec();
        let mut cur = Cursor::new(data);
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"abc".to_vec());
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"defgh".to_vec());
        assert!(bs.next(&mut cur).unwrap().is_none());
    }

    #[test]
    fn chunked_eof_mid_chunk_errors() {
        // read1() semantics: the partial data arrives first, the error comes
        // on the next call when more is demanded and the socket is at EOF.
        let hs = vec![hdr(b"transfer-encoding", b"chunked")];
        let mut bs = BodyStream::from_headers(&hs, 200, "GET");
        let mut cur = Cursor::new(b"5\r\nhel".to_vec());
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"hel".to_vec());
        assert!(bs.next(&mut cur).is_err());
    }

    #[test]
    fn chunked_partial_chunk_is_returned_early() {
        // A 64 KiB+ chunk trickles: read1() returns what has arrived, not
        // the whole chunk.
        let hs = vec![hdr(b"transfer-encoding", b"chunked")];
        let mut bs = BodyStream::from_headers(&hs, 200, "GET");
        let mut cur = Cursor::new(b"A\r\nxy".to_vec());
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"xy".to_vec());
        // Still mid-chunk: demand more, get EOF error (no CRLF yet).
        assert!(bs.next(&mut cur).is_err());
    }

    #[test]
    fn chunk_extensions_are_ignored() {
        let hs = vec![hdr(b"transfer-encoding", b"chunked")];
        let mut bs = BodyStream::from_headers(&hs, 200, "GET");
        let mut cur = Cursor::new(b"5;foo=bar\r\nhello\r\n0\r\n\r\n".to_vec());
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"hello".to_vec());
        assert!(bs.next(&mut cur).unwrap().is_none());
    }

    #[test]
    fn chunk_sizes_follow_python_int_syntax() {
        assert_eq!(parse_chunk_size(b"  +5\r\n"), Some(5));
        assert_eq!(parse_chunk_size(b"0x5\r\n"), Some(5));
        assert_eq!(parse_chunk_size(b"0x_5\r\n"), Some(5));
        assert_eq!(parse_chunk_size(b"+0x_5\r\n"), Some(5));
        assert_eq!(parse_chunk_size(b"5_0\r\n"), Some(0x50));
        assert_eq!(parse_chunk_size(b"5x\r\n"), None);
        assert_eq!(parse_chunk_size(b"-1\r\n"), None);
    }

    #[test]
    fn chunk_crlf_is_deferred_until_the_next_read() {
        let hs = vec![hdr(b"transfer-encoding", b"chunked")];
        let mut bs = BodyStream::from_headers(&hs, 200, "GET");
        let mut cur = Cursor::new(b"5\r\nhello\r\n0\r\n\r\n".to_vec());
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"hello".to_vec());
        // The payload ends at byte 8; the following CRLF has not been eaten.
        assert_eq!(bs.start, 8);
        assert!(bs.next(&mut cur).unwrap().is_none());
    }

    #[test]
    fn lf_only_chunk_lines_and_trailers_are_accepted() {
        let hs = vec![hdr(b"transfer-encoding", b"chunked")];
        let mut bs = BodyStream::from_headers(&hs, 200, "GET");
        let mut cur = Cursor::new(b"5;foo=bar\nhello\r\n0\nX-Trailer: yes\n\n".to_vec());
        assert_eq!(bs.next(&mut cur).unwrap().unwrap(), b"hello".to_vec());
        assert!(bs.next(&mut cur).unwrap().is_none());
    }
}
