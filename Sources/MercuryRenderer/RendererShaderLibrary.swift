//
//  RendererShaderLibrary.swift
//  MercuryRenderer
//
//  Loads MercuryRenderer's own compiled Metal library.
//
//  Each Swift package compiles its .metal sources into its own
//  default.metallib inside its resource bundle (Bundle.module), so a
//  pipeline can only use functions from the package that compiled them.
//  MercuryRenderer's passes (tonemap, bloom, MetalFX composite) load their
//  functions from here; a consumer's own shaders stay in its own library.
//

import Metal

public enum RendererShaderLibrary {

    /// Loads MercuryRenderer's compiled Metal library.
    /// Returns nil if the shaders failed to compile/link.
    public static func make(_ device: MTLDevice) -> MTLLibrary? {
        try? device.makeDefaultLibrary(bundle: .module)
    }

    /// Throwing variant for initializers that already throw.
    static func require(_ device: MTLDevice) throws -> MTLLibrary {
        guard let library = make(device) else {
            throw RendererError.shaderCreationFailed("MercuryRenderer default.metallib not found in Bundle.module")
        }
        return library
    }
}
