# Prism Central v4 list pagination.
# Source this after die is defined. Callers must provide api_call.
#
# $page is zero-based. $limit is 100, the API maximum (valid range is 1-100;
# the default of 50 drops anything after the first page).
# A page is the last one when (page + 1) * limit >= metadata.totalAvailableResults.
# If that count is missing, the self link matching the last link means the same thing.
# isTruncated=true means this page is not the end, even when it is short.
#
# ntnx_foreach_page PATH [extra_query] calls NTNX_PAGE_VISITOR once per page
# with NTNX_PAGE_BODY set. The visitor sets NTNX_PAGE_STOP=1 to stop early.

NTNX_PAGE_LIMIT=100
NTNX_PAGE_BODY=""
NTNX_PAGE_NUMBER=0
NTNX_PAGE_STOP=0
NTNX_PAGE_VISITOR=""

ntnx_list_path() {
  local path="$1" extra="${2:-}" page="$3"
  local query='$page='"${page}"'&$limit='"${NTNX_PAGE_LIMIT}"
  if [[ -n "$extra" ]]; then
    query="${query}&${extra}"
  fi
  if [[ "$path" == *'?'* ]]; then
    printf '%s&%s' "$path" "$query"
  else
    printf '%s?%s' "$path" "$query"
  fi
}

# Returns 0 when another page is required, 1 when this page is the last, 2 on a parse error.
ntnx_page_more() {
  local body="$1" page="$2" verdict
  verdict=$(printf '%s\n' "$body" | jq -r --argjson page "$page" --argjson limit "$NTNX_PAGE_LIMIT" '
    def as_int(v):
      if v == null then null
      elif (v | type) == "number" then v
      elif (v | type) == "string" then (v | tonumber? // null)
      else null end;
    def flag(name):
      ([.metadata.flags[]? | select((.name // "") == name) | .value] | first);
    def href(rel):
      ([.metadata.links[]?
        | select((.rel // "" | ascii_downcase) == rel)
        | .href] | first) // "";
    (as_int(.metadata.totalAvailableResults)) as $total
    | (flag("isTruncated")) as $truncated
    | ((.data // []) | length) as $count
    | if $total != null then
        if (($page + 1) * $limit) >= $total then "done" else "more" end
      elif (href("self") != "" and href("self") == href("last")) then
        "done"
      elif ($truncated == true or $truncated == "true") then
        "more"
      elif $count < $limit then
        "done"
      else
        "more"
      end
  ') || return 2
  [[ "$verdict" == "more" ]]
}

ntnx_foreach_page() {
  local path="$1" extra="${2:-}"
  local page=0 body more rc
  NTNX_PAGE_STOP=0
  while true; do
    if (( page >= 1000 )); then
      die "Prism Central list ${path} still has more results after 1000 pages."
    fi
    body=$(api_call GET "$(ntnx_list_path "$path" "$extra" "$page")") || return 1
    NTNX_PAGE_BODY="$body"
    NTNX_PAGE_NUMBER="$page"
    if [[ -n "${NTNX_PAGE_VISITOR:-}" ]]; then
      "$NTNX_PAGE_VISITOR" || return 1
    fi
    if [[ "$NTNX_PAGE_STOP" == "1" ]]; then
      return 0
    fi
    more=0
    if ntnx_page_more "$body" "$page"; then
      more=1
    else
      rc=$?
      if [[ "$rc" -ne 1 ]]; then
        die "Could not read pagination metadata for ${path}."
      fi
    fi
    if [[ "$more" -eq 0 ]]; then
      return 0
    fi
    page=$((page + 1))
  done
}
