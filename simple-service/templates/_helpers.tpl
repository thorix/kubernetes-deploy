{{/*
Expand the name of the chart.
*/}}
{{- define "simple-service.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
*/}}
{{- define "simple-service.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "simple-service.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "simple-service.labels" -}}
helm.sh/chart: {{ include "simple-service.chart" . }}
{{ include "simple-service.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "simple-service.selectorLabels" -}}
app.kubernetes.io/name: {{ include "simple-service.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "simple-service.serviceAccountName" -}}
{{- if ((.Values.serviceAccount).create) | default false }}
{{- default (include "simple-service.fullname" .) ((.Values.serviceAccount).name) }}
{{- else }}
{{- default "default" ((.Values.serviceAccount).name) }}
{{- end }}
{{- end }}

{{/*
Get the target port for the service
*/}}
{{- define "simple-service.targetPort" -}}
{{- if ((.Values.service).targetPort) }}
{{- .Values.service.targetPort }}
{{- else }}
{{- .Values.containerPort | default 8080 }}
{{- end }}
{{- end }}

{{/*
Pod template annotations: podAnnotations plus checksum/config, a hash of the
rendered ConfigMap. Changing the ConfigMap changes the pod template, so the
workload rolls and picks up the new config. Without it, a ConfigMap edit only
changes the object; a pod that reads config at startup (or copies it in an
initContainer) keeps running the old one. Opt out with
configMap.rolloutOnChange: false for apps that hot-reload their config.
The hash is taken with the helm.sh/chart label pinned to 1.1.0, so a chart
version bump alone does not change it and roll every consumer's pods.
*/}}
{{- define "simple-service.podAnnotations" -}}
{{- $annotations := deepCopy (.Values.podAnnotations | default dict) -}}
{{- $cm := .Values.configMap | default dict -}}
{{- $chartLabel := printf "helm.sh/chart: %s" (include "simple-service.chart" .) -}}
{{- $pinnedLabel := printf "helm.sh/chart: %s-1.1.0" .Chart.Name -}}
{{- if and $cm.enabled (ne (toString $cm.rolloutOnChange) "false") -}}
{{- $_ := set $annotations "checksum/config" (include (print $.Template.BasePath "/configmap.yaml") . | replace $chartLabel $pinnedLabel | sha256sum) -}}
{{- end -}}
{{- if ne (toString $cm.rolloutOnChange) "false" -}}
{{- $hasExtra := false -}}
{{- range $_, $e := .Values.extraConfigMaps -}}{{- if $e -}}{{- $hasExtra = true -}}{{- end -}}{{- end -}}
{{- if $hasExtra -}}
{{- $_ := set $annotations "checksum/extra-config" (include (print $.Template.BasePath "/extra-configmaps.yaml") . | replace $chartLabel $pinnedLabel | sha256sum) -}}
{{- end -}}
{{- end -}}
{{- with $annotations -}}
{{ toYaml . }}
{{- end -}}
{{- end -}}
