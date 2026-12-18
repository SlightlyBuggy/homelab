.PHONY: sync diff apply-manifests sync-portfolio sync-rain-barrel sync-randosense sync-randosense-db sync-randosense-garage sync-randosense-contribute sync-randosense-pipeline

apply-manifests:
	kubectl apply -f manifests/

sync: apply-manifests
	helmfile sync

diff:
	helmfile diff

sync-portfolio:
	helmfile sync -l name=hunter-portfolio

sync-rain-barrel:
	helmfile sync -l name=rain-barrel-automation

sync-randosense:
	helmfile sync -l name=randosense-map

sync-randosense-db:
	helmfile sync -l name=randosense-db

sync-randosense-garage:
	helmfile sync -l name=randosense-garage

sync-randosense-contribute:
	helmfile sync -l name=randosense-contribute

sync-randosense-pipeline:
	helmfile sync -l name=randosense-pipeline
