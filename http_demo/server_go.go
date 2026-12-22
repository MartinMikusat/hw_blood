package main

import (
	"fmt"
	"net/http"
	"runtime"
)

func main() {
	runtime.GOMAXPROCS(2)
	body := []byte("Hello, World!")
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write(body)
	})
	fmt.Println("go net/http (GOMAXPROCS=2) listening on :18082")
	if err := http.ListenAndServe(":18082", nil); err != nil {
		panic(err)
	}
}
