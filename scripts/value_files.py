"""Helm value file order, as argocd/templates/applicationset.yaml builds it.

Shared by render-diff.sh and deploy-chaos.sh.
"""


def value_files(app, chart_path, src, cluster, overlays):
    """Value files for one deploy file source, in order.

    Paths are relative to the chart. "$config/..." points into the config repo
    and is listed only when overlays is true.
    """
    listed = "valuesFiles" in src
    files = list(src["valuesFiles"] or []) if listed else ["values.yaml"]
    # Only the first cluster layers a prod values file from this repo.
    if cluster == "rye":
        if chart_path == app:
            files.append("values.prod.yaml")
        elif chart_path.startswith(app + "/"):
            files.append("../" * (len(chart_path.split("/")) - 1) + "values.prod.yaml")
        else:
            files.append(f"../{app}/values.prod.yaml")
    if overlays:
        if listed:
            files += [f"$config/{cluster}/{app}/{v.split('/')[-1]}" for v in src["valuesFiles"] or []]
        else:
            files.append(f"$config/{cluster}/{app}/values.yaml")
    return files
