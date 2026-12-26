import Darwin

/// 연결 하나가 소켓을 둘씩 쓰므로, 한꺼번에 열 수 있는 파일 수의 낮은 기본 한도를 올린다.
func raiseOpenFileLimit() {
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 8192 else { return }
    limit.rlim_cur = min(8192, limit.rlim_max)
    setrlimit(RLIMIT_NOFILE, &limit)
}
