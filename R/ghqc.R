#' Run the ghqc UI as a background job
#'
#' Starts the ghqc web UI as a supervised background R process and opens it in
#' the browser. Any previously running ghqc server is stopped first. Use
#' [ghqc_stop()] to stop the server, [ghqc_status()] to check its status, or
#' [ghqc_reconnect()] to reopen the browser tab without restarting the server.
#'
#' @param directory Path to the project directory. Defaults to the project root
#'   as determined by [here::here()].
#' @param port Integer port to bind the server to. If `NULL` (default), a
#'   random available port is selected automatically.
#' @param config_dir Path to the ghqc configuration directory. If `NULL`
#'   (default), ghqc uses its default configuration discovery logic.
#' @param bind Address for the server to listen on, as a single string. If
#'   `NULL` (default), the server binds `"127.0.0.1"` (IPv4 loopback). IPv4 (`"0.0.0.0"`), IPv6 (`"::"`),
#'   and Bracketed IPv6 (`"[::1]"`) are accepted. Requires the ghqc CLI to be at least version 0.8.0.
#' @param log_level Level [ghqc_log()] shows by default for this server,
#'   defaulting to `DEBUG`. The server itself always logs at full verbosity, so
#'   lowering the level later never loses output.
#' @param ipv4_only `r lifecycle::badge("deprecated")` Deprecated in favour of
#'   `bind`, and only accepted for ghqc cli `< 0.8.0`, where it is the only way
#'   to set the bind address; there `FALSE` emits no flag, leaving that binary's
#'   own default. On 0.8.0 and later any use of it errors, `FALSE` included.
#' @return Called for its side effect of starting the server and opening the
#'   browser. Returns `NULL` invisibly.
#'
#' @examples
#' \dontrun{
#' # Start with defaults (project root, random port, IPv4 loopback)
#' ghqc()
#'
#' # Start on a specific port
#' ghqc(port = 8080)
#'
#' # Start for a subdirectory with a custom config location
#' ghqc(directory = "analysis", config_dir = "~/.config/ghqc")
#'
#' # Listen on IPv6 loopback instead of the default 127.0.0.1
#' ghqc(bind = "::1")
#' }
#'
#' @export
ghqc <- function(
  directory = here::here(),
  port = NULL,
  config_dir = NULL,
  bind = NULL,
  log_level = Sys.getenv("GHQC_LOG_LEVEL", "DEBUG"),
  ipv4_only = lifecycle::deprecated()
) {
  ghqc_stop()

  log_level <- .validate_log_level(log_level)

  directory <- directory |> here::here() |> fs::path_abs() |> fs::path_expand()

  port <- if (!is.null(port)) {
    if (!is.numeric(port)) {
      cli::cli_abort("Argument {.code port} must be numeric")
    }
    port
  } else {
    random_port()
  }

  run_args <- c(
    "ui",
    "--directory",
    directory,
    "--no-open",
    "--port",
    port,
    # always capture at max verbosity; `ghqc_log()` filters for display
    .verbosity_flag("TRACE")
  )

  url_args <- c(
    "ui",
    "url",
    "--port",
    port
  )

  if (!is.null(config_dir)) {
    config_dir <- config_dir |> here::here() |> fs::path_abs()
    run_args <- c(run_args, "--config-dir", here::here(config_dir))
  }

  bind_spec <- .resolve_bind(bind, ipv4_only)
  run_args <- c(run_args, bind_spec$flags)
  url_args <- c(url_args, bind_spec$flags)

  url <- glue::glue("http://{.url_host(bind_spec$addr)}:{port}")
  if (.check_min_version("0.3.1") && !.is_rstudio()) {
    res <- .run_ghqc(url_args)
    if (res$status != 0) {
      cli::cli_alert_warning(
        "Failed to determine url. Defaulting to {url}"
      )
    } else {
      url <- res$stdout
    }
  }

  log_file <- tempfile("ghqc-", fileext = ".log")
  proc <- processx::process$new(
    .ghqc_exe(),
    args = run_args,
    stdout = log_file,
    stderr = "2>&1",
    supervise = TRUE
  )

  if (!wait_for_server(port, host = bind_spec$addr, log_file = log_file)) {
    err <- .read_log_chunk(log_file)
    if (nzchar(trimws(err))) {
      cli::cli_abort("ghqc server failed to start:\n{err}")
    } else {
      cli::cli_abort("ghqc server did not start within the timeout period")
    }
  }

  .ghqc_env$proc <- proc
  .ghqc_env$url <- url
  .ghqc_env$log_file <- log_file
  .ghqc_env$log_position <- 0L
  .ghqc_env$log_level <- log_level

  cli::cli_alert_success(
    "ghqc server started successfully at {url}. Will stop when the R process ends"
  )

  if (rstudioapi::isAvailable()) {
    rstudioapi::viewer(url)
  } else {
    utils::browseURL(url)
  }
}

# Resolve the `bind` argument and the deprecated `ipv4_only` argument.
#
# Returns:
#   addr  - the address to reach the server on, wildcards mapped to loopback
#   flags - CLI flags to append, chosen for the installed binary
.resolve_bind <- function(bind, ipv4_only) {
  supports_bind <- .check_min_version("0.8.0")

  # both provided, always error
  if (!is.null(bind) && lifecycle::is_present(ipv4_only)) {
    cli::cli_abort(c(
      "Arguments {.code bind} and {.code ipv4_only} cannot both be supplied.",
      "i" = if (supports_bind) {
        "{.code ipv4_only} is deprecated; supply {.code bind} on its own."
      } else {
        "{.code bind} needs ghqc cli >= 0.8.0; supply {.code ipv4_only} on its\
        own, or upgrade with {.code ghqc::ghqc_install()}."
      }
    ))
  }

  # only `ipv4_only` present. Superseded by `bind` on 0.8.0 and later
  if (lifecycle::is_present(ipv4_only)) {
    if (supports_bind) {
      cli::cli_abort(
        "Argument {.code ipv4_only} is not supported for ghqc cli >= 0.8.0.\
        Binding to {.val 127.0.0.1} is now the default behavior"
      )
    }
    if (!is.logical(ipv4_only) || length(ipv4_only) != 1L || is.na(ipv4_only)) {
      cli::cli_abort(
        "Argument {.code ipv4_only} must be a single {.code TRUE} or {.code FALSE}"
      )
    }

    lifecycle::deprecate_warn(
      when = "1.1.0",
      what = "ghqc(ipv4_only)",
      with = "ghqc(bind)",
      details = "`bind` supersedes `ipv4_only` in ghqc cli 0.8.0 and defaults\
      to `127.0.0.1`. Upgrade with `ghqc::ghqc_install()` to use it."
    )

    return(list(
      addr = "127.0.0.1",
      flags = if (isTRUE(ipv4_only)) "--ipv4-only" else character()
    ))
  }

  # only `bind` present
  if (!is.null(bind)) {
    .check_installed()
    if (!supports_bind) {
      cli::cli_abort(
        "Argument {.code bind} is not supported for ghqc cli < 0.8.0.\
        Upgrade with {.code ghqc::ghqc_install()} to use it"
      )
    }

    bind <- .validated_bind_input(bind)
    return(list(
      addr = .listen_addr(bind),
      flags = c("--bind", bind)
    ))
  }

  list(
    addr = "127.0.0.1",
    flags = character()
  )
}

.validated_bind_input <- function(bind) {
  if (
    !is.character(bind) ||
      length(bind) != 1L ||
      is.na(bind) ||
      !nzchar(trimws(bind))
  ) {
    cli::cli_abort(c(
      "Argument {.code bind} must be a single address string, such as\
      {.val 127.0.0.1} or {.val ::1}.",
      "i" = "To use the deprecated {.code ipv4_only} flag, pass it by name."
    ))
  }
  bind <- trimws(bind)

  # one bracket without its partner is a typo
  if (xor(startsWith(bind, "["), endsWith(bind, "]"))) {
    cli::cli_abort(
      "Argument {.code bind} has mismatched brackets: {.val {bind}}"
    )
  }

  bind
}

# The address to actually reach a given bind address on. Wildcards are not
# reachable as-is, so they map to the matching loopback address.
.listen_addr <- function(addr) {
  bare <- sub("^\\[(.*)\\]$", "\\1", addr)
  switch(bare, "0.0.0.0" = "127.0.0.1", "::" = "::1", bare)
}

# Render a listen address as a URL host: IPv6 literals need brackets.
.url_host <- function(addr) {
  if (grepl(":", addr, fixed = TRUE)) paste0("[", addr, "]") else addr
}

# Wait until the server is accepting connections.
#
# R's socketConnection() is IPv4-only and cannot reach an IPv6 listener even at
# `::1`, so for those we watch the log for the line the CLI writes once it is
# listening.
wait_for_server <- function(
  port,
  host = "127.0.0.1",
  log_file = NULL,
  timeout = 15
) {
  deadline <- Sys.time() + timeout
  ipv6 <- grepl(":", host, fixed = TRUE)

  while (Sys.time() < deadline) {
    ready <- if (ipv6) {
      !is.null(log_file) &&
        file.exists(log_file) &&
        any(grepl(
          "running at",
          readLines(log_file, warn = FALSE),
          fixed = TRUE
        ))
    } else {
      tryCatch(
        suppressWarnings({
          con <- socketConnection(host, port, timeout = 0.5, open = "r+")
          close(con)
          TRUE
        }),
        error = function(e) FALSE
      )
    }

    if (isTRUE(ready)) {
      return(invisible(TRUE))
    }
    Sys.sleep(0.1)
  }
  invisible(FALSE)
}

#' Stop the running ghqc background server
#'
#' Kills the supervised background process started by [ghqc()]. If no server is
#' running, a message is printed and the function returns silently.
#'
#' @return `NULL` invisibly.
#'
#' @examples
#' \dontrun{
#' ghqc()
#' ghqc_stop()
#' }
#'
#' @export
ghqc_stop <- function() {
  proc <- .ghqc_env$proc
  if (is.null(proc)) {
    cli::cli_alert_info("No background ghqc server is running")
    return(invisible(NULL))
  }
  if (!proc$is_alive()) {
    cli::cli_alert_info("ghqc server has already stopped")
    .ghqc_env$proc <- NULL
    return(invisible(NULL))
  }
  proc$kill()
  .ghqc_env$proc <- NULL
  .ghqc_env$log_position <- 0L
  cli::cli_alert_success("ghqc server stopped")
  invisible(NULL)
}

#' Check the status of the ghqc background server
#'
#' Reports whether the server started by [ghqc()] is currently running and, if
#' so, prints its URL.
#'
#' @return The stored server URL invisibly, or `NULL` invisibly if no server
#'   has been started this session.
#'
#' @examples
#' \dontrun{
#' ghqc()
#' ghqc_status()
#' }
#'
#' @export
ghqc_status <- function() {
  url <- .ghqc_env$url

  if (is.null(url)) {
    cli::cli_alert_info("No ghqc server has been started this session.")
    return(invisible(NULL))
  }

  proc <- .ghqc_env$proc

  if (!is.null(proc) && proc$is_alive()) {
    cli::cli_alert_info("ghqc server is running at {url}")
  } else {
    cli::cli_alert_info("ghqc server has stopped (was at {url})")
  }

  invisible(url)
}

#' Reopen the ghqc UI in the browser
#'
#' Opens a browser tab pointing to a ghqc server that is already running in the
#' background. This is useful after accidentally closing the browser tab without
#' stopping the server. If no server is running, a message is printed instead.
#'
#' @return The stored server URL invisibly, or `NULL` invisibly if no server is
#'   running.
#'
#' @examples
#' \dontrun{
#' ghqc()
#' ghqc_reconnect()
#' }
#'
#' @export
ghqc_reconnect <- function() {
  url <- .ghqc_env$url
  if (is.null(url)) {
    cli::cli_alert_info(
      "No ghqc server has been started this session. Use ghqc() to start one."
    )
    return(invisible(NULL))
  }

  proc <- .ghqc_env$proc
  if (is.null(proc) || !proc$is_alive()) {
    cli::cli_alert_info(
      "ghqc server has stopped. Use ghqc() to start a new one."
    )
    return(invisible(NULL))
  }

  if (rstudioapi::isAvailable()) {
    rstudioapi::viewer(url)
  } else {
    utils::browseURL(url)
  }
  invisible(url)
}
