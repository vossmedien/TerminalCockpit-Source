# Mercury mobile design references

`current-orchestrator-debug.png` shows the existing orchestrator view in the isolated iOS 27 simulator, using source `2b23039c` plus the Debug configuration correction subsequently committed in `6e95db4c`. It uses the app's `--demo` fixture and does not prove paired native execution.

`project-coordinator-reference.png` is an ImageGen layout proposal based on that screenshot. Its names, contacts, native states and receipts are fictional design content. The implementation adapts its grouping to existing native controls; acceptance requires the exact Mac/iPhone candidate.

`project-chat-current-fc267cb4.png` is the failed first visible UI journey: the private storage directory was missing and the global voice launcher covered the project composer. `project-chat-voice-scope-reference.png` is the subsequent ImageGen orientation for removing that global launcher from the project chat. Its message and receipt contents are fictional.

`receipt-overlap-current-d57b7e96.png` is the exact simulator candidate after retained receipts obscured the project entry buttons. `receipt-layout-reference.png` is the ImageGen orientation for giving those receipts their own vertical space above navigation. The generated mockup omits the existing coordinator links; implementation preserves them and all original receipt data. It is design orientation, not runtime evidence.
