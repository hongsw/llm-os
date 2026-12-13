pub fn respond(request: String) -> String {
  "reply:" <> request
}

// The Microkit PD invokes this exported function directly.  Keeping the
// service pure means that its request/response path has no POSIX or OTP
// dependency: the PD supplies the request binary and owns supervision.
pub fn child(request: String) -> String {
  respond(request)
}
