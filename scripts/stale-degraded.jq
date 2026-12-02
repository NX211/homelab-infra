# Splits an Argo CD resource tree's unhealthy nodes into those that judge the
# release under test (`blocking`) and those left over from before it (`stale`).
#
# A CronJob is Degraded while its newest Job failed, and stays so until the next
# scheduled run succeeds: a daily cron that failed on the previous image keeps
# the app Degraded for a day after the release that fixes it. So a Degraded Job
# created before $cutoff (the staging bump), or a Degraded CronJob whose newest
# Job is, says nothing about this release. Anything else unhealthy blocks.
#
# Usage: jq --arg cutoff <ISO-8601> -f stale-degraded.jq <resource-tree.json>

def ts: sub("\\.[0-9]+"; "") | fromdateiso8601;

($cutoff | ts) as $c
| [.nodes[]?] as $nodes
| [$nodes[] | select(.kind == "Job")] as $jobs
| def newest_job($cj):
    [$jobs[] | select(any(.parentRefs[]?; .kind == "CronJob" and .name == $cj.name and .namespace == $cj.namespace))]
    | max_by(.createdAt);
  def stale:
    .health.status == "Degraded"
    and (
      (.kind == "Job" and .createdAt != null and (.createdAt | ts) < $c)
      or (.kind == "CronJob" and ((newest_job(.) // {}).createdAt) as $t | $t != null and ($t | ts) < $c)
    );
  [$nodes[] | select(.health.status? and .health.status != "Healthy")]
  | { stale: [.[] | select(stale) | "\(.kind)/\(.name)"],
      blocking: [.[] | select(stale | not) | "\(.kind)/\(.name): \(.health.status) \(.health.message // "")"] }
