package adb

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
)

// 종료 코드. 앱의 AdbCommand와 맞춘다.
const (
	exitOK          = 0
	exitFailed      = 1
	exitUsage       = 2
	exitNotAccepted = 3 // 코드가 틀렸거나 adbd가 이 키를 모른다
)

// Command는 앱이 엔진 실행 파일에 맡기는 하위 명령을 실행하고 종료 코드를 돌려준다. 상대는 항상 이 탭의 adbd다.
//
//	adb-pair  키파일 포트 코드
//	adb-shell 키파일 포트 명령
func Command(ctx context.Context, args []string, out io.Writer) int {
	if len(args) != 4 {
		return exitUsage
	}
	key, err := LoadKey(args[1])
	if err != nil {
		fmt.Fprintln(out, err)
		return exitFailed
	}
	addr := net.JoinHostPort("127.0.0.1", args[2])
	switch args[0] {
	case "adb-pair":
		err = Pair(ctx, addr, args[3], key)
	case "adb-shell":
		var output string
		output, err = Shell(ctx, addr, args[3], key)
		fmt.Fprint(out, output)
	default:
		return exitUsage
	}
	if err != nil {
		fmt.Fprintln(out, err)
	}
	switch {
	case err == nil:
		return exitOK
	case errors.Is(err, ErrWrongCode), errors.Is(err, ErrNotPaired):
		return exitNotAccepted
	default:
		return exitFailed
	}
}
