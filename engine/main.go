package main

import (
	"context"
	"os"

	"hiddenlink/engine/internal/adb"
)

func main() { os.Exit(adb.Command(context.Background(), os.Args[1:], os.Stdout)) }
