package main

import (
	"context"
	"fmt"
	"os"
	"time"

	"adbtry/adb"
)

// 사용법: adbtry pair <주소> <코드> <키 파일> | adbtry shell <주소> <명령> <키 파일>
func main() {
	key, err := adb.LoadKey(os.Args[4])
	if err != nil {
		panic(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	switch os.Args[1] {
	case "pair":
		err = adb.Pair(ctx, os.Args[2], os.Args[3], key)
	case "shell":
		var output string
		output, err = adb.Shell(ctx, os.Args[2], os.Args[3], key)
		fmt.Print(output)
	}
	if err != nil {
		fmt.Println("ERROR", err)
		os.Exit(1)
	}
	fmt.Println("OK", os.Args[1])
}
