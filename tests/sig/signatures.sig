type ParseError = Empty | BadDigit(String)
fn twice : (() -> a) -> a
fn apply : ((a) -> b, a) -> b
fn compose : ((a) -> b, (b) -> c) -> (a) -> c
fn stop : (String) -> Never
fn digit : (String) -> Int ! {Fail<ParseError>}
fn chatty : (Int) -> Int ! {Async, Console, Stderr}
fn main : () -> Unit ! {Console}
