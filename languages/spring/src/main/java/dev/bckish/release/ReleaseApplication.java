package dev.bckish.release;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

@SpringBootApplication
@RestController
public class ReleaseApplication {
    public static void main(String[] args) { SpringApplication.run(ReleaseApplication.class, args); }

    @GetMapping("/healthz")
    String health() { return "ok"; }

    @GetMapping("/version")
    String version() { return "spring:" + System.getenv().getOrDefault("APP_VERSION", "unknown"); }
}
