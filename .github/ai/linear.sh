#!/usr/bin/env bash
# Minimal Linear client for the AI ticket workflow. Env: LINEAR_API_KEY
set -euo pipefail

gql() { # gql <query> <variables JSON>
  local out
  out=$(jq -n --arg q "$1" --argjson v "$2" '{query: $q, variables: $v}' |
    curl -sS --fail-with-body --max-time 30 "${LINEAR_URL:-https://api.linear.app/graphql}" \
      -H "Authorization: $LINEAR_API_KEY" -H 'Content-Type: application/json' -d @-) ||
    { echo "Linear request failed: $out" >&2; return 1; }
  if jq -e '.errors' <<<"$out" >/dev/null; then
    echo "Linear error: $(jq -c '[.errors[].message]' <<<"$out")" >&2; return 1
  fi
  jq '.data' <<<"$out"
}

cmd=${1:?usage: linear.sh next|get|move|comment|swap-label ...}

if [[ $cmd == next ]]; then # next TEAM "Status" "label" -> key of one matching issue, or nothing
  gql 'query($team: String!, $state: String!, $label: String!) {
    issues(first: 1, filter: {
      team: {key: {eq: $team}}, state: {name: {eqIgnoreCase: $state}},
      labels: {some: {name: {eqIgnoreCase: $label}}}
    }) { nodes { identifier } } }' \
    "$(jq -n --arg t "$2" --arg s "$3" --arg l "$4" '{team: $t, state: $s, label: $l}')" |
    jq -r '.issues.nodes[0].identifier // empty'
  exit
fi

key=${2:?missing issue key}
[[ $key =~ ^[A-Z][A-Z0-9]*-[0-9]+$ ]] || { echo "Invalid issue key" >&2; exit 2; }

issue=$(gql 'query($id: String!) { issue(id: $id) {
    id identifier title description state { name }
    labels { nodes { id name } }
    team { id states(first: 100) { nodes { id name } } } } }' \
  "$(jq -n --arg id "$key" '{id: $id}')" | jq '.issue')
id=$(jq -r '.id' <<<"$issue")

update() { # update <IssueUpdateInput JSON>
  gql 'mutation($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success } }' \
    "$(jq -n --arg id "$id" --argjson i "$1" '{id: $id, input: $i}')" | jq -e '.issueUpdate.success' >/dev/null
}

case $cmd in
  get) echo "$issue" ;;

  move) # move KEY "Status name"
    state=$(jq -r --arg s "$3" '[.team.states.nodes[] | select((.name | ascii_downcase) == ($s | ascii_downcase)) | .id][0] // empty' <<<"$issue")
    [[ -n $state ]] || { echo "This Linear team has no status called '$3'" >&2; exit 1; }
    update "$(jq -n --arg s "$state" '{stateId: $s}')" ;;

  comment) # comment KEY "markdown"
    gql 'mutation($input: CommentCreateInput!) { commentCreate(input: $input) { success } }' \
      "$(jq -n --arg id "$id" --arg b "$3" '{input: {issueId: $id, body: $b}}')" | jq -e '.commentCreate.success' >/dev/null ;;

  swap-label) # swap-label KEY remove add  (the added label must already exist in Linear)
    remove=$(jq --arg l "$3" '[.labels.nodes[] | select((.name | ascii_downcase) == ($l | ascii_downcase)) | .id]' <<<"$issue")
    add=$(gql 'query($name: String!) { issueLabels(filter: {name: {eqIgnoreCase: $name}}) { nodes { id team { id } } } }' \
      "$(jq -n --arg n "$4" '{name: $n}')" |
      jq --arg t "$(jq -r '.team.id' <<<"$issue")" '[.issueLabels.nodes[] | select(.team == null or .team.id == $t) | .id][:1]')
    [[ $add != '[]' ]] || echo "::warning::Label '$4' does not exist in Linear; only removing '$3'"
    update "$(jq -n --argjson r "$remove" --argjson a "$add" '{removedLabelIds: $r, addedLabelIds: $a}')" ;;

  *) echo "Unknown command: $cmd" >&2; exit 2 ;;
esac
