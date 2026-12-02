# Splits an Argo CD resource tree's unhealthy nodes into `stale` (a Degraded
# CronJob-owned Job created before $cutoff, or a Degraded CronJob whose newest
# Job was) and `blocking` (everything else). A CronJob latches Degraded until its
# next run.
#
# Usage: jq --arg cutoff <ISO-8601> -f stale-degraded.jq <resource-tree.json>

def ts: sub("\\.[0-9]+"; "") | fromdateiso8601;

($cutoff | ts) as $c
| def pre: . != null and ts < $c;
  [.nodes[]?] as $nodes
| [$nodes[] | select(.kind == "Job")] as $jobs
| def newest_job($cj):
    [$jobs[] | select(any(.parentRefs[]?; .kind == "CronJob" and .name == $cj.name and .namespace == $cj.namespace))]
    | max_by(.createdAt);
  def stale:
    .health.status == "Degraded"
    and ((.kind == "Job" and any(.parentRefs[]?; .kind == "CronJob") and (.createdAt | pre))
         or (.kind == "CronJob" and (newest_job(.).createdAt | pre)));
  [$nodes[] | select((.health.status // "Healthy") != "Healthy")]
  | { stale: [.[] | select(stale) | "\(.kind)/\(.name)"],
      blocking: [.[] | select(stale | not) | "\(.kind)/\(.name): \(.health.status) \(.health.message // "")"] }
