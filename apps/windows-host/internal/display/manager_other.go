//go:build !windows

package display

type noopController struct{}

func NewController(stateDir string) Controller { return &noopController{} }
func (n *noopController) RecoverPending()      {}
func (n *noopController) Prepare(targetW, targetH int, privacy bool) AdaptResult {
	return AdaptResult{Width: targetW, Height: targetH, ExactAspect: true, PrivacyActive: privacy}
}
func (n *noopController) SetPrivacy(enabled bool) (bool, string) { return enabled, "" }
func (n *noopController) Restore()                               {}
func (n *noopController) Close()                                 {}
