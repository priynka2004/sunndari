// FILE: screens/portfolio_manage_screen.dart
// SCREEN: Portfolio — grid of photos/videos, upload, reorder, open detail.
//
// APIs used:
//   GET /artists/portfolio/get_all/
//   GET /core/service-sub-category/get_all/
//   POST /artists/portfolio/create/
//   DELETE /artists/portfolio/delete/

import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import '../theme/tokens.dart';
import '../utils/share_profile.dart' show shareOrigin;
import '../widgets/common.dart';
import '../models/artist/portfolio.dart';
import '../models/artist/create_portfolio.dart';
import '../models/core/service_sub_category.dart';
import '../models/enums/media_type_enum.dart';
import '../utils/app_feedback.dart';
import '../utils/service_locator.dart';
import '../utils/media_url.dart';
import '../utils/video_limits.dart';
import 'portfolio_detail_screen.dart';
import 'onboarding/artist_page_services_steps.dart' show kMakeupTypeCategory;
import '../utils/api_logger.dart';
import '../utils/approval_status.dart' show ApprovalStatusKind;
import '../widgets/video_viewer.dart';

/// SCREEN: Portfolio — grid of photos/videos, upload, reorder, open detail.
class PortfolioManageScreen extends StatefulWidget {
  final bool embedded;
  const PortfolioManageScreen({super.key, this.embedded = false});

  @override
  State<PortfolioManageScreen> createState() => _PortfolioManageScreenState();
}

/// State of [PortfolioManageScreen] — holds the screen data and logic.
class _PortfolioManageScreenState extends State<PortfolioManageScreen> {
  bool _loading = true;
  bool _uploading = false;
  String? _error;
  List<Portfolio> _items = [];
  List<ServiceSubCategory> _subCategories = [];

  int? _sharingId;

  /// While a video is still being processed by the server, the list is re-read every few seconds.
  Timer? _processingPoll;

  /// Categories the artist can pick for a photo: active ones, without the helper "Makeup Type" rows
  /// (HD / Airbrush share names with real services and only confuse the list).
  List<ServiceSubCategory> get _pickableSubCategories => _subCategories
      .where((s) => s.isActive && (s.categoryName ?? '').trim().toLowerCase() != kMakeupTypeCategory.toLowerCase())
      .toList();

  /// Category (service) name shown on a photo; falls back to the caption, then nothing.
  String _categoryLabel(Portfolio p) {
    final m = _subCategories.where((s) => s.subCategoryId == p.subCategoryId);
    if (m.isNotEmpty && m.first.name.trim().isNotEmpty) return m.first.name.trim();
    return (p.caption ?? '').trim();
  }

  /// Runs once when the screen opens; starts: _load().
  @override
  void initState() {
    super.initState();
    _load();
    _loadApprovalKinds();
  }

  // id -> approved / pending / rejected, from /core/approval-status/get_all/.
  // Customers only see items an admin approved, so each tile shows where its item stands.
  Map<int, ApprovalStatusKind> _approvalKinds = {};

  Future<void> _loadApprovalKinds() async {
    try {
      final list = await ServiceLocator.coreService.getApprovalStatuses();
      final map = <int, ApprovalStatusKind>{};
      for (final st in list) {
        final n = st.name.trim().toLowerCase();
        map[st.statusId] = n.contains('approv')
            ? ApprovalStatusKind.approved
            : n.contains('reject')
            ? ApprovalStatusKind.rejected
            : n.contains('pending')
            ? ApprovalStatusKind.pending
            : ApprovalStatusKind.unknown;
      }
      if (mounted) setState(() => _approvalKinds = map);
    } catch (_) {
      // No badges if the list can't be loaded; nothing else depends on it.
    }
  }

  Widget _reviewBadge(int? id) {
    if (_approvalKinds.isEmpty) return const SizedBox.shrink();
    final kind = id == null ? ApprovalStatusKind.pending : (_approvalKinds[id] ?? ApprovalStatusKind.unknown);
    late final String text;
    late final Color color;
    switch (kind) {
      case ApprovalStatusKind.approved:
        text = 'Visible to customers';
        color = const Color(0xFF2E7D32);
        break;
      case ApprovalStatusKind.pending:
        text = 'Under review · not visible yet';
        color = const Color(0xFFEF6C00);
        break;
      case ApprovalStatusKind.rejected:
        text = 'Rejected · not visible';
        color = const Color(0xFFC62828);
        break;
      default:
        return const SizedBox.shrink();
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(10)),
      child: Text(text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Colors.white)),
    );
  }

  /// Frees the timer when the screen closes.
  @override
  void dispose() {
    _processingPoll?.cancel();
    super.dispose();
  }

  /// Starts / stops the background re-read depending on whether a video is still processing.
  void _syncProcessingPoll() {
    final anyProcessing = _items.any((p) => p.isProcessing);
    if (!anyProcessing) {
      _processingPoll?.cancel();
      _processingPoll = null;
      return;
    }
    _processingPoll ??= Timer.periodic(const Duration(seconds: 8), (_) {
      if (mounted) _load(silent: true);
    });
  }

  /// Loads this screen's data.
  /// Uses 2 APIs (see inline notes). [silent] = background refresh without the spinner.
  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final results = await Future.wait([
        // API call: artistService.getAllPortfolios → GET /artists/portfolio/get_all/
        ServiceLocator.artistService.getAllPortfolios(limit: 30),
        // API call: coreService.getAllServiceSubCategories → GET /core/service-sub-category/get_all/
        ServiceLocator.coreService.getAllServiceSubCategories(limit: 100),
      ]);
      if (!mounted) return;
      setState(() {
        _items = results[0].data as List<Portfolio>;
        _subCategories = results[1].data as List<ServiceSubCategory>;
        _loading = false;
      });
      _syncProcessingPoll();
    } catch (e) {
      if (!mounted || silent) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  /// Adds the item.
  /// API: artistService.createPortfolio → POST /artists/portfolio/create/
  Future<void> _add() async {
    // Photo or video? (Videos are shrunk by the server — up to 300 MB and 90 seconds, see VideoLimits.)
    final isVideo = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: AiraColors.card,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 12, 8, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.photo_outlined, color: AiraColors.roseDeep),
                title: const Text('Add Photo'),
                onTap: () => Navigator.pop(ctx, false),
              ),
              ListTile(
                leading: const Icon(Icons.videocam_outlined, color: AiraColors.roseDeep),
                title: const Text('Add Video'),
                subtitle: const Text('Up To 90 Seconds'),
                onTap: () => Navigator.pop(ctx, true),
              ),
            ],
          ),
        ),
      ),
    );
    if (isVideo == null || !mounted) return;

    // The original file is sent as it is — the server shrinks it (photo up to 25 MB).
    final XFile? xfile = isVideo
        ? await ImagePicker().pickVideo(source: ImageSource.gallery, maxDuration: VideoLimits.maxDuration)
        : await ImagePicker().pickImage(source: ImageSource.gallery);

    if (xfile == null) return;
    if (!mounted) return;

    if (isVideo) {
      final problem = await VideoLimits.problem(xfile);
      if (problem != null) {
        if (mounted) AppFeedback.showInfo(context, problem);
        return;
      }
      if (!mounted) return;
    }

    final pickable = _pickableSubCategories;
    int? subCategoryId = pickable.isNotEmpty ? pickable.first.subCategoryId : null;

    final captionCtrl = TextEditingController();

    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: AiraColors.card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(24),
        ),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheet) {
            return SafeArea(
              child: SingleChildScrollView(
                padding: EdgeInsets.only(
                  left: 24,
                  right: 24,
                  top: 20,
                  bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Add To Portfolio',
                      style: AiraText.serif(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                      ),
                    ),

                    const SizedBox(height: 20),

                    if (pickable.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        decoration: BoxDecoration(
                          color: AiraColors.bg,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: AiraColors.hair),
                        ),
                        child: DropdownButtonHideUnderline(
                          child: DropdownButton<int>(
                            isExpanded: true,
                            value: subCategoryId,
                            items: pickable
                                .map(
                                  (s) => DropdownMenuItem<int>(
                                value: s.subCategoryId,
                                child: Text(s.name),
                              ),
                            )
                                .toList(),
                            onChanged: (value) {
                              setSheet(() {
                                subCategoryId = value;
                              });
                            },
                          ),
                        ),
                      ),

                    const SizedBox(height: 16),

                    Container(
                      decoration: BoxDecoration(
                        color: AiraColors.bg,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: AiraColors.hair),
                      ),
                      child: TextField(
                        controller: captionCtrl,
                        maxLines: 3,
                        textInputAction: TextInputAction.done,
                        decoration: const InputDecoration(
                          border: InputBorder.none,
                          hintText: "Caption (Optional)",
                          contentPadding: EdgeInsets.all(16),
                        ),
                      ),
                    ),

                    const SizedBox(height: 24),

                    PrimaryButton(
                      label: 'Upload',
                      expand: true,
                      onTap: () {
                        Navigator.pop(ctx, true);
                      },
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );

    if (confirmed != true) return;

    setState(() => _uploading = true);

    try {
      // API call: artistService.createPortfolio → POST /artists/portfolio/create/
      await ServiceLocator.artistService.createPortfolio(
        CreatePortfolio(
          mediaType: isVideo ? MediaTypeEnum.video : MediaTypeEnum.image,
          subCategoryId: subCategoryId ?? 1,
          file: xfile,
          caption: captionCtrl.text.trim().isEmpty
              ? null
              : captionCtrl.text.trim(),
        ),
      );

      await _load();

      if (mounted) {
        AppFeedback.showSuccess(
          context,
          isVideo ? 'Video Uploaded ✓ It Will Be Ready After Processing.' : 'Added To Your Portfolio ✓',
        );
      }
    } catch (e) {
      if (mounted) {
        AppFeedback.showError(context, e);
      }
    } finally {
      captionCtrl.dispose();

      if (mounted) {
        setState(() => _uploading = false);
      }
    }
  }

  /// Deletes the item.
  /// API: artistService.deletePortfolio → DELETE /artists/portfolio/delete/
  Future<void> _delete(Portfolio p) async {
    setState(() => _items = _items.where((x) => x.portfolioId != p.portfolioId).toList());
    try {
      // API call: artistService.deletePortfolio → DELETE /artists/portfolio/delete/
      await ServiceLocator.artistService.deletePortfolio(p.portfolioId);
    } catch (e) {
      if (mounted) {
        AppFeedback.showError(context, e);
      }
      _load();
    }
  }

  /// Extension from url.
  String _extensionFromUrl(String url) {
    final clean = url.split('?').first;
    final dot = clean.lastIndexOf('.');
    if (dot == -1) return '.jpg';
    final ext = clean.substring(dot);
    if (ext.length < 2 || ext.length > 5) return '.jpg';
    return ext;
  }

  /// Shares via the share sheet.
  Future<void> _share(Portfolio p) async {
    final url = resolveMediaUrl(p.fileUrl);
    if (url == null) return;

    setState(() => _sharingId = p.portfolioId);
    try {
      final response = await ApiLog.get(Uri.parse(url), tag: 'HTTP/download');
      if (response.statusCode != 200) {
        throw Exception("Couldn't Load This Image To Share.");
      }
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/portfolio_${p.portfolioId}${_extensionFromUrl(url)}');
      await file.writeAsBytes(response.bodyBytes);

      if (!mounted) return;
      await Share.shareXFiles(
        [XFile(file.path)],
        text: (p.caption != null && p.caption!.isNotEmpty) ? p.caption : 'Shared Via Sunndari',
        sharePositionOrigin: shareOrigin(context),
      );
    } catch (e) {
      if (mounted) AppFeedback.showError(context, e);
    } finally {
      if (mounted) setState(() => _sharingId = null);
    }
  }

  /// Builds the UI.
  @override
  Widget build(BuildContext context) {
    final Widget content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
          child: Row(
            children: [
              if (!widget.embedded) ...[
                SunndariBackChip(onTap: () => Navigator.of(context).pop()),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Text('Portfolio', style: AiraText.serif(fontSize: 19, fontWeight: FontWeight.w600)),
              ),
              PrimaryButton(
                label: _uploading ? 'Uploading…' : 'Add',
                small: true,
                icon: Icons.add,
                onTap: _uploading ? null : _add,
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator(strokeWidth: 2.4, color: AiraColors.rose))
              : _error != null
              ? AiraErrorState(message: _error!, onRetry: _load)
              : _items.isEmpty
              ? Center(
            child: Text('No Portfolio Items Yet — Tap Add To Upload Your Photos Or Videos.',
                textAlign: TextAlign.center,
                style: AiraText.sans(fontSize: 13.5, color: AiraColors.charcoalSoft)),
          )
              : GridView.builder(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 0.82,
            ),
            itemCount: _items.length,
            itemBuilder: (context, i) {
              final p = _items[i];
              final sharingThis = _sharingId == p.portfolioId;
              final isVideo = p.mediaType.toLowerCase().contains('video');
              return GestureDetector(
                onTap: () async {
                  if (isVideo && p.isProcessing) {
                    AppFeedback.showInfo(context, 'This Video Is Still Being Processed. It Will Be Ready Shortly.');
                    return;
                  }
                  if (isVideo && p.processingFailed) {
                    AppFeedback.showWarning(
                        context, p.processingError ?? 'We Could Not Process This Video. Please Try Another File.');
                    return;
                  }
                  if (isVideo) {
                    // Videos play in the full-screen player (the detail screen is for photos).
                    final videoUrl = resolveMediaUrl(p.fileUrl);
                    if (videoUrl != null) await showVideoViewer(context, url: videoUrl, title: p.caption);
                    return;
                  }
                  // Navigates to PortfolioDetailScreen
                  final changed = await Navigator.of(context).push<bool>(
                    MaterialPageRoute(builder: (_) => PortfolioDetailScreen(portfolio: p)),
                  );
                  if (changed == true) _load();
                },
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (isVideo)
                        Stack(
                          fit: StackFit.expand,
                          children: [
                            if ((resolveMediaUrl(p.posterUrl ?? '') ?? '').isNotEmpty)
                              Image.network(
                                resolveMediaUrl(p.posterUrl!)!,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => Container(color: AiraColors.blush),
                              )
                            else
                              Container(color: AiraColors.blush),
                            Center(
                              child: p.isProcessing
                                  ? Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const SizedBox(
                                    width: 26,
                                    height: 26,
                                    child: CircularProgressIndicator(strokeWidth: 2.4, color: AiraColors.rose),
                                  ),
                                  const SizedBox(height: 8),
                                  Text('Processing…',
                                      style: AiraText.sans(fontSize: 11.5, color: AiraColors.charcoal)),
                                ],
                              )
                                  : p.processingFailed
                                  ? Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 10),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(Icons.error_outline, size: 32, color: AiraColors.errorText),
                                    const SizedBox(height: 6),
                                    Text(
                                      p.processingError ?? 'Could Not Process This Video',
                                      maxLines: 3,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.center,
                                      style: AiraText.sans(fontSize: 11, color: AiraColors.errorText),
                                    ),
                                  ],
                                ),
                              )
                                  : const Icon(Icons.play_circle_fill_rounded, size: 48, color: AiraColors.rose),
                            ),
                          ],
                        )
                      else
                        Image.network(
                          resolveMediaUrl(p.fileUrl) ?? '',
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => Container(color: AiraColors.blush),
                        ),
                      Positioned(
                        left: 6,
                        right: 6,
                        bottom: 6,
                        child: Align(alignment: Alignment.bottomLeft, child: _reviewBadge(p.approvalStatusId)),
                      ),
                      Positioned(
                        top: 6,
                        left: 6,
                        child: GestureDetector(
                          onTap: sharingThis ? null : () => _share(p),
                          child: Container(
                            padding: const EdgeInsets.all(6),
                            decoration: const BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
                            child: sharingThis
                                ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                            )
                                : const Icon(Icons.ios_share, size: 14, color: Colors.white),
                          ),
                        ),
                      ),
                      Positioned(
                        top: 6,
                        right: 6,
                        child: GestureDetector(
                          onTap: () => _delete(p),
                          child: Container(
                            padding: const EdgeInsets.all(6),
                            decoration: const BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
                            child: const Icon(Icons.close, size: 14, color: Colors.white),
                          ),
                        ),
                      ),
                      if (_categoryLabel(p).isNotEmpty)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                            color: Colors.black38,
                            child: Text(_categoryLabel(p),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AiraText.sans(fontSize: 11, color: Colors.white)),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
    if (widget.embedded) return content;
    return Scaffold(
      backgroundColor: AiraColors.bg,
      body: SafeArea(child: content),
    );
  }
}